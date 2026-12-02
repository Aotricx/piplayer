#!/usr/bin/env python3
"""Spotify Connect (go-librespot) -> PiPlayer now-playing writer.

Follows go-librespot's websocket (`ws://127.0.0.1:<port>/events`, JSON {"type","data"})
and writes $XDG_RUNTIME_DIR/piplayer/nowplaying-spotify.json + art-spotify.jpg
(see ARCHITECTURE.md). On every (re)connect the state is re-synced from `GET /status`.
When go-librespot goes away the source is published as "stopped" immediately, so the
orb never shows a stale "playing". Everything untrusted is type-checked; a bad event is
logged and ignored.
"""
import json
import os
import signal
import sys
import threading
import time
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import connect_np as np  # noqa: E402

SOURCE = "spotify"


def log(*a):
    print("spotify-meta:", *a, file=sys.stderr, flush=True)


def _list_str(v):
    if not isinstance(v, list):
        return []
    return [np.text(x, 200) for x in v if isinstance(x, str) and np.text(x, 200)]


class SpotifyState:
    def __init__(self, directory=None, clock=time.time, fetch=np.fetch_image, threaded=True, name=""):
        self.dir = np.ensure_dir(directory)
        self.clock = clock
        self.name = name
        self.lock = threading.RLock()
        self.state = "stopped"
        self.title = self.artist = self.album = ""
        self.last = None
        self.art = np.ArtSlot(SOURCE, self.dir, self._art_changed, fetch=fetch, threaded=threaded)

    # -- publishing -------------------------------------------------------------
    def _snap(self):
        return (self.state, self.title, self.artist, self.album, self.art.path if self.state != "stopped" else "")

    def flush(self, force=False):
        with self.lock:
            snap = self._snap()
            if snap == self.last and not force:
                return
            state, title, artist, album, art = snap
            np.write_nowplaying(SOURCE, state, title, artist, album, art,
                                updated=self.clock(), directory=self.dir)
            self.last = snap

    def _art_changed(self):
        try:
            self.flush()
        except Exception as e:  # never kill the worker thread
            log("flush after art failed:", repr(e))

    # -- state ------------------------------------------------------------------
    def _set_track(self, t):
        """t: a go-librespot track dict (metadata event / status.track)."""
        if not isinstance(t, dict):
            return
        self.title = np.text(t.get("name"))
        self.artist = ", ".join(_list_str(t.get("artist_names")))
        self.album = np.text(t.get("album_name"))
        self.art.set_url(t.get("album_cover_url"))

    def _clear(self):
        self.title = self.artist = self.album = ""
        self.art.reset()

    def handle(self, ev):
        """Apply one websocket event (already json-decoded). Unknown/garbage is ignored."""
        if not isinstance(ev, dict):
            return
        t = ev.get("type")
        data = ev.get("data")
        if not isinstance(t, str):
            return
        with self.lock:
            if t == "metadata":
                self._set_track(data)
            elif t == "playing":
                self.state = "playing"
            elif t == "paused":
                self.state = "paused"
            elif t in ("stopped", "inactive"):
                self.state = "stopped"
                self._clear()
            elif t == "playback_error":
                if isinstance(data, dict) and data.get("stage") == "session":
                    self.state = "stopped"
                    self._clear()
                else:
                    return
            else:
                return  # will_play / not_playing / seek / volume / cluster / queue ... irrelevant
            self.flush()

    def sync_status(self, status):
        """Resync from a GET /status body (after (re)connecting)."""
        with self.lock:
            if not isinstance(status, dict):
                return
            track = status.get("track")
            if status.get("stopped") is True or not isinstance(track, dict):
                self.state = "stopped"
                self._clear()
            else:
                self._set_track(track)
                self.state = "paused" if status.get("paused") else "playing"
            self.flush(force=True)

    def disconnected(self):
        with self.lock:
            self.state = "stopped"
            self._clear()
            self.flush(force=True)


def http_json(url, timeout=3):
    with urllib.request.urlopen(url, timeout=timeout) as r:
        body = r.read(4 * 1024 * 1024).decode("utf-8", "replace")
    return json.loads(body) if body.strip() else None  # 204 No Content: no active session


def run_once(st, port, stop):
    """One connection lifetime. Returns when the socket drops; raises on connect failure."""
    from websockets.sync.client import connect  # python3-websockets
    base = "127.0.0.1:%d" % port
    with connect("ws://%s/events" % base, open_timeout=5, ping_interval=20, ping_timeout=20,
                 max_size=8 * 1024 * 1024) as ws:
        try:
            st.sync_status(http_json("http://%s/status" % base) or {})
        except Exception as e:
            log("status sync failed:", repr(e))
        np.set_up(SOURCE, st.name, True, st.dir)
        log("connected")
        while not stop.is_set():
            try:
                msg = ws.recv(timeout=1)
            except TimeoutError:
                continue
            try:
                st.handle(json.loads(msg))
            except Exception as e:
                log("bad event ignored:", repr(e))


def main():
    port = int(os.environ.get("PIPLAYER_SPOTIFY_API_PORT", "3678"))
    st = SpotifyState(name=os.environ.get("PIPLAYER_NAME", "PiPlayer"))
    stop = threading.Event()
    signal.signal(signal.SIGTERM, lambda *a: stop.set())
    signal.signal(signal.SIGINT, lambda *a: stop.set())
    st.flush(force=True)  # publish initial "stopped"
    delay = 1.0
    last_err = None
    while not stop.is_set():
        t0 = time.time()
        try:
            run_once(st, port, stop)
            last_err = None
        except Exception as e:
            if repr(e) != last_err:  # don't spam the journal while go-librespot is down
                log("connection lost:", repr(e))
            last_err = repr(e)
        st.disconnected()
        np.set_up(SOURCE, "", False, st.dir)
        # back off up to 5 s, but a long-lived connection resets it
        delay = 1.0 if time.time() - t0 > 30 else min(delay * 2, 5.0)
        stop.wait(delay)
    st.disconnected()
    np.set_up(SOURCE, "", False, st.dir)


if __name__ == "__main__":
    main()
