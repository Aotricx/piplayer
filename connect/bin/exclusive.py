#!/usr/bin/env python3
"""One audible source at a time (best effort).

PipeWire happily mixes every source, so when a source *starts* playing this pauses the
others that are currently playing. It watches the now-playing files (the contract all
writers already follow), so it needs no changes in the other components:

  spotify  -> POST /player/pause on go-librespot
  upnp     -> AVTransport Pause on gmediarender
  cast     -> mpv IPC "pause" (the phone's cast UI is not told; tap play there to resume)
  airplay / bluetooth -> cannot be paused from here (left playing, mixed)

Only a transition to "playing" triggers it, and only the newest starter wins, so two
sources never fight. Disable with PIPLAYER_EXCLUSIVE=0 in /etc/piplayer/piplayer.env.
"""
import glob
import json
import os
import signal
import socket
import sys
import threading
import time
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import connect_np as np  # noqa: E402
import upnp_client as up  # noqa: E402


def log(*a):
    print("exclusive:", *a, file=sys.stderr, flush=True)


def pause_spotify(_):
    port = int(os.environ.get("PIPLAYER_SPOTIFY_API_PORT", "3678"))
    req = urllib.request.Request("http://127.0.0.1:%d/player/pause" % port, data=b"", method="POST")
    urllib.request.urlopen(req, timeout=3).read()


def pause_upnp(_):
    base = int(os.environ.get("PIPLAYER_UPNP_PORT", "49494"))
    uuid_file = os.environ.get("PIPLAYER_UPNP_UUID_FILE") or os.path.join(
        os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state"), "piplayer", "upnp-uuid")
    ctl = up.find_control_url(up.read_uuid(uuid_file), base)
    if ctl:
        up.soap(ctl, "Pause", {"InstanceID": "0"})


def pause_cast(directory):
    sock_path = os.environ.get("PIPLAYER_MPV_SOCKET") or os.path.join(directory, "mpv-cast.sock")
    s = socket.socket(socket.AF_UNIX)
    s.settimeout(3)
    try:
        s.connect(sock_path)
        s.sendall(b'{"command":["set_property","pause",true]}\n')
        s.recv(4096)
    finally:
        s.close()


PAUSERS = {"spotify": pause_spotify, "upnp": pause_upnp, "cast": pause_cast}
KNOWN = ("spotify", "upnp", "cast", "airplay", "bluetooth")


class Arbiter:
    def __init__(self, directory, pausers=None):
        self.dir = directory
        self.pausers = PAUSERS if pausers is None else pausers
        self.prev = None  # {source: state}; None = first scan (never act on what was already there)

    def read(self):
        cur = {}
        for p in glob.glob(os.path.join(self.dir, "nowplaying-*.json")):
            try:
                with open(p) as f:
                    d = json.load(f)
                src = d.get("source") if isinstance(d, dict) else None
                st = d.get("state") if isinstance(d, dict) else None
                upd = d.get("updated") if isinstance(d, dict) else 0
                if src in KNOWN and st in np.STATES:
                    cur[src] = (st, float(upd) if isinstance(upd, (int, float)) else 0.0)
            except (OSError, ValueError):
                continue
        return cur

    def tick(self):
        """One scan. Returns the list of sources it asked to pause."""
        cur = self.read()
        paused = []
        if self.prev is not None:
            starters = [s for s, (st, upd) in cur.items()
                        if st == "playing" and self.prev.get(s, ("stopped", 0))[0] != "playing"]
            if starters:
                winner = max(starters, key=lambda s: cur[s][1])
                for other, (st, _) in cur.items():
                    if other != winner and st == "playing":
                        fn = self.pausers.get(other)
                        if fn is None:
                            log("%s started; cannot pause %s (left mixed)" % (winner, other))
                            continue
                        try:
                            fn(self.dir)
                            paused.append(other)
                            log("%s started; paused %s" % (winner, other))
                        except Exception as e:
                            log("%s started; pausing %s failed: %r" % (winner, other, e))
        self.prev = cur
        return paused


def main():
    if os.environ.get("PIPLAYER_EXCLUSIVE", "1") in ("0", "no", "false", "off"):
        log("disabled (PIPLAYER_EXCLUSIVE=0); idling")
        signal.pause()
        return
    stop = threading.Event()
    signal.signal(signal.SIGTERM, lambda *a: stop.set())
    signal.signal(signal.SIGINT, lambda *a: stop.set())
    arb = Arbiter(np.ensure_dir())
    while not stop.is_set():
        try:
            arb.tick()
        except Exception as e:
            log("tick failed:", repr(e))
        stop.wait(0.5)


if __name__ == "__main__":
    main()
