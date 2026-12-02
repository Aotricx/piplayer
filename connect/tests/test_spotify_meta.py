import json
import os
import tempfile
import threading
import time
import unittest

import _common as c
import spotify_meta as sm
import connect_np as np

COVER = "https://i.scdn.co/image/abc"
COVER2 = "https://i.scdn.co/image/def"


def meta(name="Song", artists=("A", "B"), album="LP", cover=COVER):
    return {"type": "metadata", "data": {
        "uri": "spotify:track:1", "name": name, "artist_names": list(artists),
        "album_name": album, "album_cover_url": cover, "position": 0, "duration": 1000}}


class Base(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.t = [1000.0]
        self.fetch = c.fetcher({COVER: c.JPEG, COVER2: c.PNG})
        self.st = sm.SpotifyState(self.d, clock=lambda: self.t[0], fetch=self.fetch, threaded=False)

    def ev(self, type_, data=None):
        self.t[0] += 1
        self.st.handle({"type": type_, "data": data})

    def doc(self):
        with open(os.path.join(self.d, "nowplaying-spotify.json")) as f:
            return json.load(f)


class T(Base):
    def test_full_flow(self):
        self.t[0] += 1
        self.st.handle(meta())
        self.ev("will_play", {"uri": "x"})
        self.ev("playing", {"uri": "x"})
        d = self.doc()
        self.assertEqual((d["source"], d["state"], d["title"], d["artist"], d["album"]),
                         ("spotify", "playing", "Song", "A, B", "LP"))
        self.assertEqual(d["art"], os.path.join(self.d, "art-spotify.jpg"))
        with open(d["art"], "rb") as f:
            self.assertEqual(f.read(), c.JPEG)
        self.ev("paused", {})
        self.assertEqual(self.doc()["state"], "paused")
        self.ev("playing", {})
        self.assertEqual(self.doc()["state"], "playing")
        self.ev("stopped", {})
        d = self.doc()
        self.assertEqual((d["state"], d["title"], d["art"]), ("stopped", "", ""))
        self.assertFalse(os.path.exists(os.path.join(self.d, "art-spotify.jpg")))

    def test_metadata_while_stopped_does_not_start(self):
        self.st.handle(meta())
        self.assertEqual(self.doc()["state"], "stopped")
        self.ev("paused", {})
        d = self.doc()
        self.assertEqual((d["state"], d["title"]), ("paused", "Song"))

    def test_next_track_same_album_keeps_art_new_album_swaps(self):
        self.st.handle(meta())
        self.ev("playing", {})
        self.st.handle(meta(name="Two"))
        self.assertEqual(self.fetch.calls, [COVER])  # same cover: no refetch
        self.assertTrue(self.doc()["art"])
        self.st.handle(meta(name="Three", cover=COVER2))
        d = self.doc()
        self.assertEqual((d["title"], self.fetch.calls[-1]), ("Three", COVER2))
        with open(d["art"], "rb") as f:
            self.assertEqual(f.read(), c.PNG)

    def test_art_failure_and_missing(self):
        self.st.handle(meta(cover="https://nope/x"))
        self.ev("playing", {})
        self.assertEqual(self.doc()["art"], "")
        self.st.handle(meta(cover=None))
        self.st.handle(meta(cover=12))
        self.st.handle(meta(cover="javascript:alert(1)"))
        self.assertEqual(self.doc()["art"], "")
        self.assertEqual(self.doc()["title"], "Song")

    def test_inactive_and_session_error_stop(self):
        self.st.handle(meta())
        self.ev("playing", {})
        self.ev("inactive", None)
        self.assertEqual(self.doc()["state"], "stopped")
        self.st.handle(meta())
        self.ev("playing", {})
        self.ev("playback_error", {"stage": "load", "message": "x"})
        self.assertEqual(self.doc()["state"], "playing")  # skippable track error: carry on
        self.ev("playback_error", {"stage": "session"})
        self.assertEqual(self.doc()["state"], "stopped")

    def test_garbage_never_raises_or_corrupts(self):
        self.st.handle(meta())
        self.ev("playing", {})
        before = self.doc()
        for g in [None, 5, "x", [], {}, {"type": 3}, {"type": None, "data": {}},
                  {"type": "metadata", "data": "no"}, {"type": "metadata", "data": None},
                  {"type": "metadata", "data": {"name": 5, "artist_names": "x", "album_name": []}},
                  {"type": "cluster", "data": {"devices": []}}, {"type": "volume", "data": {"value": 5}},
                  {"type": "seek", "data": 1}, {"type": "will_play"}, {"type": "not_playing", "data": {}}]:
            self.st.handle(g)
        d = self.doc()
        self.assertEqual(d["state"], "playing")
        # garbage metadata blanks the text rather than crashing; state untouched
        self.assertIn(d["title"], ("Song", ""))
        self.assertEqual(before["source"], d["source"])

    def test_control_chars_and_long_text(self):
        self.st.handle(meta(name="A\x00B\x07C\n D " + "x" * 2000, artists=["a\x1b", 5, None, ""]))
        self.ev("playing", {})
        d = self.doc()
        self.assertTrue(d["title"].startswith("ABC\n D"))
        self.assertLessEqual(len(d["title"]), 500)
        self.assertEqual(d["artist"], "a")

    def test_unchanged_is_not_rewritten(self):
        self.st.handle(meta())
        self.ev("playing", {})
        u = self.doc()["updated"]
        self.ev("volume", {"value": 3, "max": 100})
        self.ev("seek", {"position": 5})
        self.ev("playing", {})
        self.assertEqual(self.doc()["updated"], u)

    def test_status_sync(self):
        self.st.sync_status({"stopped": False, "paused": True, "track": {
            "name": "S", "artist_names": ["X"], "album_name": "Al", "album_cover_url": COVER}})
        d = self.doc()
        self.assertEqual((d["state"], d["title"], d["artist"]), ("paused", "S", "X"))
        self.st.sync_status({"stopped": False, "paused": False, "track": {"name": "S"}})
        self.assertEqual(self.doc()["state"], "playing")
        self.st.sync_status({"stopped": True, "track": None})
        self.assertEqual(self.doc()["state"], "stopped")
        self.st.sync_status("garbage")
        self.st.sync_status({"stopped": False, "paused": False, "track": None})
        self.assertEqual(self.doc()["state"], "stopped")

    def test_disconnect_publishes_stopped(self):
        self.st.handle(meta())
        self.ev("playing", {})
        self.st.disconnected()
        d = self.doc()
        self.assertEqual((d["state"], d["art"]), ("stopped", ""))

    def test_only_expected_files_in_dir(self):
        self.st.handle(meta())
        self.ev("playing", {})
        self.assertEqual(sorted(os.listdir(self.d)), ["art-spotify.jpg", "nowplaying-spotify.json"])


class Http(unittest.TestCase):
    def test_status_204_means_no_session(self):
        """go-librespot answers GET /status with 204 + empty body when nothing is loaded."""
        import http.server

        class H(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(204)
                self.end_headers()

            def log_message(self, *a):
                pass
        srv = http.server.HTTPServer(("127.0.0.1", 0), H)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            self.assertIsNone(sm.http_json("http://127.0.0.1:%d/status" % srv.server_address[1]))
        finally:
            srv.shutdown()


class Threaded(unittest.TestCase):
    def test_slow_art_for_old_track_is_discarded(self):
        d = tempfile.mkdtemp()
        gate = threading.Event()

        def fetch(url):
            if url == COVER:
                gate.wait(5)
            return c.JPEG if url == COVER else c.PNG
        st = sm.SpotifyState(d, fetch=fetch, threaded=True)
        st.handle(meta(cover=COVER))
        st.handle({"type": "playing", "data": {}})
        st.handle(meta(name="New", cover=COVER2))
        deadline = time.time() + 5
        art = os.path.join(d, "art-spotify.jpg")
        while time.time() < deadline and not os.path.exists(art):
            time.sleep(0.02)
        gate.set()
        time.sleep(0.3)
        with open(art, "rb") as f:
            self.assertEqual(f.read(), c.PNG)  # the slow, stale JPEG never overwrote it
        with open(os.path.join(d, "nowplaying-spotify.json")) as f:
            self.assertEqual(json.load(f)["title"], "New")


class Ws(unittest.TestCase):
    """End-to-end over a real websocket + /status endpoint (skipped without python3-websockets)."""

    def test_run_once(self):
        try:
            from websockets.sync.server import serve
        except ImportError:
            self.skipTest("python3-websockets not installed")
        import http.server

        class H(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                body = json.dumps({"stopped": False, "paused": True, "track": {
                    "name": "Boot", "artist_names": ["Z"], "album_name": "", "album_cover_url": ""}}).encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *a):
                pass

        def handler(ws):
            ws.send("not json")
            ws.send(json.dumps(meta(name="Live", cover="")))
            ws.send(json.dumps({"type": "playing", "data": {}}))
            time.sleep(1.5)  # keep it open while the test reads files

        with serve(handler, "127.0.0.1", 0) as srv:
            port = srv.socket.getsockname()[1]
            # the same port serves /status for the sake of the test: use a tiny http server on `port+0`
            # is not possible, so run http on its own port and point only the ws at `port`.
            httpd = http.server.HTTPServer(("127.0.0.1", 0), H)
            threading.Thread(target=httpd.serve_forever, daemon=True).start()
            threading.Thread(target=srv.serve_forever, daemon=True).start()
            d = tempfile.mkdtemp()
            st = sm.SpotifyState(d, threaded=False)
            stop = threading.Event()
            orig = sm.http_json
            sm.http_json = lambda url, timeout=3: orig("http://127.0.0.1:%d/status" % httpd.server_address[1], timeout)
            try:
                t = threading.Thread(target=lambda: sm.run_once(st, port, stop), daemon=True)
                t.start()
                time.sleep(0.8)
                with open(os.path.join(d, "nowplaying-spotify.json")) as f:
                    got = json.load(f)
                self.assertEqual((got["state"], got["title"]), ("playing", "Live"))
                self.assertTrue(os.path.exists(os.path.join(d, "up-spotify.json")))
                stop.set()
                t.join(5)
            finally:
                sm.http_json = orig
                httpd.shutdown()


if __name__ == "__main__":
    unittest.main()
