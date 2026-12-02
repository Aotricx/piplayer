import json
import os
import socket
import tempfile
import threading
import unittest

import _common  # noqa: F401
import exclusive as ex


def write(d, src, state, upd):
    with open(os.path.join(d, "nowplaying-%s.json" % src), "w") as f:
        json.dump({"source": src, "state": state, "updated": upd}, f)


class T(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.calls = []
        self.arb = ex.Arbiter(self.d, {s: (lambda s=s: (lambda _d: self.calls.append(s)))() for s in ("spotify", "upnp", "cast")})

    def test_first_scan_never_acts(self):
        write(self.d, "spotify", "playing", 1)
        write(self.d, "cast", "playing", 2)
        self.assertEqual(self.arb.tick(), [])

    def test_new_starter_pauses_the_other(self):
        self.arb.tick()
        write(self.d, "cast", "playing", 1)
        self.arb.tick()                       # first source: nothing to pause
        write(self.d, "spotify", "playing", 2)
        self.assertEqual(self.arb.tick(), ["cast"])
        self.assertEqual(self.arb.tick(), [])  # no repeat while states stay as they are
        self.assertEqual(self.calls, ["cast"])

    def test_track_change_is_not_a_start(self):
        self.arb.tick()
        write(self.d, "spotify", "playing", 1)
        write(self.d, "upnp", "paused", 1)
        self.arb.tick()
        write(self.d, "spotify", "playing", 9)
        self.assertEqual(self.arb.tick(), [])

    def test_paused_sources_untouched_and_resume_counts_as_start(self):
        self.arb.tick()
        write(self.d, "spotify", "paused", 1)
        write(self.d, "upnp", "playing", 2)
        self.arb.tick()
        self.assertEqual(self.calls, [])      # upnp starting; spotify already paused
        write(self.d, "spotify", "playing", 3)
        self.assertEqual(self.arb.tick(), ["upnp"])

    def test_simultaneous_starters_newest_wins(self):
        self.arb.tick()
        write(self.d, "spotify", "playing", 5)
        write(self.d, "upnp", "playing", 7)
        self.assertEqual(self.arb.tick(), ["spotify"])

    def test_unpausable_source_is_left_alone(self):
        self.arb.tick()
        write(self.d, "airplay", "playing", 1)
        self.arb.tick()
        write(self.d, "spotify", "playing", 2)
        self.assertEqual(self.arb.tick(), [])
        self.assertEqual(self.calls, [])

    def test_failing_pauser_and_garbage_files(self):
        def boom(_d):
            raise OSError("down")
        arb = ex.Arbiter(self.d, {"cast": boom})
        arb.tick()
        with open(os.path.join(self.d, "nowplaying-bluetooth.json"), "w") as f:
            f.write("{not json")
        with open(os.path.join(self.d, "nowplaying-weird.json"), "w") as f:
            json.dump({"source": "../../x", "state": "playing"}, f)
        with open(os.path.join(self.d, "nowplaying-upnp.json"), "w") as f:
            json.dump([1, 2], f)
        write(self.d, "cast", "playing", 1)
        arb.tick()
        write(self.d, "spotify", "playing", 2)
        self.assertEqual(arb.tick(), [])      # pause failed, no crash

    def test_cast_pauser_speaks_mpv_ipc(self):
        sock = os.path.join(self.d, "mpv-cast.sock")
        got = []
        srv = socket.socket(socket.AF_UNIX)
        srv.bind(sock)
        srv.listen(1)

        def serve():
            conn, _ = srv.accept()
            got.append(conn.recv(4096))
            conn.sendall(b'{"error":"success"}\n')
            conn.close()
        t = threading.Thread(target=serve, daemon=True)
        t.start()
        ex.pause_cast(self.d)
        t.join(3)
        self.assertEqual(json.loads(got[0]), {"command": ["set_property", "pause", True]})


if __name__ == "__main__":
    unittest.main()
