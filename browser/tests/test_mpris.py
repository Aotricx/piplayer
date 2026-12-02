"""Unit + D-Bus integration tests for piplayer-mpris-bridge.
Run:  dbus-run-session -- python3 -m unittest -v test_mpris   (integration tests skip without dbus/gi)"""
import json
import os
import shutil
import socket
import tempfile
import threading
import time
import unittest

from _load import load

B = load("piplayer-mpris-bridge")
NOW = 1764628800.5


def P(status, title="T", artist=("A",), album="Al", art="", seq=1):
    return {"status": status, "meta": {"xesam:title": title, "xesam:artist": list(artist), "xesam:album": album,
                                       "mpris:artUrl": art}, "seq": seq}


class DeriveTests(unittest.TestCase):
    def art(self, u): return "/x/art.jpg"

    def test_playing(self):
        d = B.derive_doc({"c": P("Playing", "Song", ("X", "Y"), "Alb", "https://i.example/a.jpg")}, self.art, NOW)
        self.assertEqual((d["source"], d["state"], d["title"], d["artist"], d["album"], d["art"], d["updated"]),
                         ("browser", "playing", "Song", "X, Y", "Alb", "/x/art.jpg", NOW))

    def test_none_when_stopped_or_untitled(self):
        self.assertIsNone(B.derive_doc({}, self.art, NOW))
        self.assertIsNone(B.derive_doc({"c": P("Stopped")}, self.art, NOW))
        self.assertIsNone(B.derive_doc({"c": P("Playing", "", ())}, self.art, NOW))

    def test_prefers_playing_over_paused_then_newest(self):
        ps = {"a": P("Paused", "old", seq=9), "b": P("Playing", "now", seq=1)}
        self.assertEqual(B.derive_doc(ps, self.art, NOW)["title"], "now")
        ps = {"a": P("Playing", "first", seq=1), "b": P("Playing", "second", seq=2)}
        self.assertEqual(B.derive_doc(ps, self.art, NOW)["title"], "second")

    def test_hostile_metadata(self):
        for meta in (None, 5, [], {"xesam:artist": 7, "xesam:title": None}, {"xesam:title": "x" * 100000}):
            B.derive_doc({"c": {"status": "Playing", "meta": meta, "seq": 1}}, self.art, NOW)

    def test_art_not_fetched_when_no_url(self):
        calls = []
        B.derive_doc({"c": P("Playing")}, lambda u: calls.append(u) or "", NOW)
        self.assertEqual(calls, [])


class ArtTests(unittest.TestCase):
    def test_public_https_rejects_unsafe_urls(self):
        for u in ("http://example.com/a.jpg", "https://127.0.0.1/a.jpg", "https://[::1]/a.jpg", "https://192.168.1.5/x",
                  "https://localhost/x", "file:///etc/passwd", "ftp://example.com/x", "https://user:pw@example.com/x", "", "x"):
            self.assertFalse(B.public_https(u), u)

    def test_image_magic(self):
        self.assertEqual(B.image_ext(b"\xff\xd8\xff\xe0abc"), "jpg")
        self.assertEqual(B.image_ext(b"\x89PNG\r\n\x1a\nxx"), "png")
        self.assertIsNone(B.image_ext(b"RIFF....WEBP"))
        self.assertIsNone(B.image_ext(b"<html>"))

    def test_file_url_used_in_place(self):
        with tempfile.NamedTemporaryFile(suffix=".png") as f:
            self.assertEqual(B.ArtCache(lambda: None)("file://" + f.name), f.name)
        self.assertEqual(B.ArtCache(lambda: None)("file:///nonexistent/x.png"), "")


try:
    import dbus, dbus.service, dbus.mainloop.glib  # noqa: E401
    from gi.repository import GLib
    HAVE_DBUS = bool(os.environ.get("DBUS_SESSION_BUS_ADDRESS"))
except Exception:  # noqa: BLE001
    HAVE_DBUS = False


@unittest.skipUnless(HAVE_DBUS, "needs python3-dbus/gi and a session bus (dbus-run-session)")
class BusTests(unittest.TestCase):
    def setUp(self):
        from dbus.mainloop.glib import DBusGMainLoop
        DBusGMainLoop(set_as_default=True)
        self.tmp = tempfile.mkdtemp()
        os.environ["PIPLAYER_NP_DIR"] = self.tmp
        self.bus = dbus.SessionBus()
        self.loop = GLib.MainLoop()
        self.bridge = B.Bridge(self.bus, GLib)
        self.bridge.start()

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)
        os.environ.pop("PIPLAYER_NP_DIR", None)

    def spin(self, secs=0.6):
        GLib.timeout_add(int(secs * 1000), self.loop.quit)
        self.loop.run()

    def nowplaying(self):
        p = os.path.join(self.tmp, "nowplaying-browser.json")
        return json.load(open(p)) if os.path.exists(p) else None

    def test_follows_a_chromium_player(self):
        import subprocess
        mock = subprocess.Popen(["python3", os.path.join(os.path.dirname(os.path.abspath(__file__)), "mock_mpris.py")],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        try:
            self.assertEqual(mock.stdout.readline().strip(), "ready")
            self.spin(0.5)
            self.assertEqual(self.nowplaying()["state"], "paused")     # a paused, titled player still shows (dimmed)
            for cmd in ("status Playing\n", "title Brand New\n"):
                mock.stdin.write(cmd); mock.stdin.flush(); self.spin(0.5)
            d = self.nowplaying()
            self.assertEqual((d["source"], d["state"], d["title"], d["artist"], d["album"]),
                             ("browser", "playing", "Brand New", "World", "Alb"))
            mock.stdin.write("status Stopped\n"); mock.stdin.flush(); self.spin(0.5)
            self.assertIsNone(self.nowplaying())                        # stopped -> file removed
            mock.stdin.write("status Playing\n"); mock.stdin.flush(); self.spin(0.5)
            self.assertEqual(self.nowplaying()["state"], "playing")
        finally:
            mock.stdin.write("quit\n"); mock.stdin.flush(); mock.wait(timeout=5)
        self.spin(0.5)
        self.assertIsNone(self.nowplaying())                            # browser closed -> file removed


if __name__ == "__main__":
    unittest.main()
