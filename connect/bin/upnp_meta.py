#!/usr/bin/env python3
"""UPnP/DLNA renderer (gmediarender) -> PiPlayer now-playing writer.

gmediarender exposes everything over its own UPnP AVTransport service, so instead of
scraping logs this polls it on loopback: GetTransportInfo (PLAYING / PAUSED_PLAYBACK /
STOPPED ...) and GetPositionInfo (TrackURI + DIDL-Lite TrackMetaData as sent by the
control point: title / artist / album / album art). Writes
$XDG_RUNTIME_DIR/piplayer/nowplaying-upnp.json + art-upnp.jpg.
Whatever the control point does not send simply stays empty.
"""
import os
import signal
import sys
import threading
import time
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import connect_np as np  # noqa: E402
import upnp_client as up  # noqa: E402

SOURCE = "upnp"
STATE_MAP = {
    "PLAYING": "playing",
    "PAUSED_PLAYBACK": "paused", "PAUSED_RECORDING": "paused",
    "STOPPED": "stopped", "NO_MEDIA_PRESENT": "stopped",
}


def log(*a):
    print("upnp-meta:", *a, file=sys.stderr, flush=True)


def uri_title(uri):
    """Fallback title: last path segment of the media URL (no query string, no extension)."""
    try:
        seg = urllib.parse.unquote(urllib.parse.urlparse(uri).path.rsplit("/", 1)[-1])
    except Exception:
        return ""
    return np.text(seg.rsplit(".", 1)[0] if "." in seg else seg, 200)


class UpnpState:
    def __init__(self, directory=None, clock=time.time, fetch=np.fetch_image, threaded=True, name=""):
        self.dir = np.ensure_dir(directory)
        self.clock = clock
        self.name = name
        self.lock = threading.RLock()
        self.state = "stopped"
        self.title = self.artist = self.album = ""
        self.track_key = None
        self.last = None
        self.art = np.ArtSlot(SOURCE, self.dir, self._art_changed, fetch=fetch, threaded=threaded)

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
        except Exception as e:
            log("flush after art failed:", repr(e))

    def update(self, transport_state, track_uri, didl):
        """Apply one poll result. Unknown transport states (TRANSITIONING) keep the old state."""
        with self.lock:
            new = STATE_MAP.get(transport_state if isinstance(transport_state, str) else "")
            if new is None and self.state == "stopped" and transport_state == "TRANSITIONING":
                new = "playing"  # loading a track: show it rather than nothing
            if new is not None:
                self.state = new
            if self.state == "stopped":
                self.title = self.artist = self.album = ""
                self.track_key = None
                self.art.reset()
            else:
                key = (track_uri if isinstance(track_uri, str) else "", didl if isinstance(didl, str) else "")
                if key != self.track_key:
                    self.track_key = key
                    meta = up.parse_didl(key[1])
                    self.title = np.text(meta["title"]) or uri_title(key[0])
                    self.artist = np.text(meta["artist"])
                    self.album = np.text(meta["album"])
                    self.art.set_url(meta["art"])
            self.flush()

    def disconnected(self):
        with self.lock:
            self.state = "stopped"
            self.title = self.artist = self.album = ""
            self.track_key = None
            self.art.reset()
            self.flush(force=True)


def poll(st, control_url):
    info = up.soap(control_url, "GetTransportInfo")
    state = info.get("CurrentTransportState", "")
    pos = {}
    if state not in ("STOPPED", "NO_MEDIA_PRESENT", ""):
        pos = up.soap(control_url, "GetPositionInfo")
    st.update(state, pos.get("TrackURI", ""), pos.get("TrackMetaData", ""))


def main():
    base = int(os.environ.get("PIPLAYER_UPNP_PORT", "49494"))
    uuid_file = os.environ.get("PIPLAYER_UPNP_UUID_FILE") or os.path.join(
        os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state"), "piplayer", "upnp-uuid")
    st = UpnpState(name=os.environ.get("PIPLAYER_NAME", "PiPlayer"))
    stop = threading.Event()
    signal.signal(signal.SIGTERM, lambda *a: stop.set())
    signal.signal(signal.SIGINT, lambda *a: stop.set())
    st.flush(force=True)
    ctl = None
    fails = 0
    while not stop.is_set():
        if ctl is None:
            ctl = up.find_control_url(up.read_uuid(uuid_file), base)
            if ctl is None:
                stop.wait(2)
                continue
            np.set_up(SOURCE, st.name, True, st.dir)
            log("renderer found at", ctl)
        try:
            poll(st, ctl)
            fails = 0
            stop.wait(1.0)
        except Exception as e:
            fails += 1
            if fails >= 3:  # renderer gone / restarted (maybe on another port)
                log("renderer lost:", repr(e))
                st.disconnected()
                np.set_up(SOURCE, "", False, st.dir)
                ctl, fails = None, 0
            stop.wait(1.0)
    st.disconnected()
    np.set_up(SOURCE, "", False, st.dir)


if __name__ == "__main__":
    main()
