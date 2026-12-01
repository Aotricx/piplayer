import base64, json, os, random, sys, tempfile, threading, unittest
sys.path[:0] = [os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "bin"), os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")]
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__))))
import airplay_meta as am  # noqa: E402

JPEG = b"\xff\xd8\xff\xe0" + bytes(range(256)) * 40 + b"\xff\xd9"


def item(t, c, data=None):
    h = lambda s: s.encode().hex()
    if data is None:
        return ("<item><type>%s</type><code>%s</code><length>0</length></item>\n" % (h(t), h(c))).encode()
    b64 = base64.b64encode(data)
    # shairport wraps base64 in newlines
    b64 = b"\n".join(b64[i:i + 76] for i in range(0, len(b64), 76))
    return (("<item><type>%s</type><code>%s</code><length>%d</length>\n<data encoding=\"base64\">\n"
             % (h(t), h(c), len(data))).encode() + b64 + b"\n</data></item>\n")


def track(title, artist, album, art=True):
    s = item("ssnc", "mdst", b"") if False else item("ssnc", "mdst")
    s += item("core", "minm", title.encode()) + item("core", "asar", artist.encode())
    s += item("core", "asal", album.encode())
    if art:
        s += item("ssnc", "PICT", JPEG)
    s += item("ssnc", "mden")
    return s


class Base(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.t = [1000.0]
        self.st = am.AirplayState(self.d, clock=lambda: self.t[0])
        self.p = am.ItemParser()

    def feed(self, data, chunk=None):
        i = 0
        while i < len(data):
            n = chunk or len(data)
            for it in self.p.feed(data[i:i + n]):
                self.t[0] += 1
                self.st.handle(it)
            i += n

    def doc(self):
        with open(os.path.join(self.d, "nowplaying-airplay.json")) as f:
            return json.load(f)

    def files(self):
        return sorted(os.listdir(self.d))


class T(Base):
    def test_full_flow(self):
        self.feed(item("ssnc", "pbeg") + track("Héllo ☃", "Art", "Alb"))
        d = self.doc()
        self.assertEqual((d["source"], d["state"], d["title"], d["artist"], d["album"]),
                         ("airplay", "playing", "Héllo ☃", "Art", "Alb"))
        self.assertEqual(d["art"], os.path.join(self.d, "art-airplay.jpg"))
        self.assertEqual(open(d["art"], "rb").read(), JPEG)
        self.assertIsInstance(d["updated"], float)
        self.feed(item("ssnc", "paus"))
        self.assertEqual(self.doc()["state"], "paused")
        self.assertEqual(self.doc()["title"], "Héllo ☃")
        self.feed(item("ssnc", "prsm"))
        self.assertEqual(self.doc()["state"], "playing")
        self.feed(item("ssnc", "pend"))
        d = self.doc()
        self.assertEqual((d["state"], d["title"], d["art"]), ("stopped", "", ""))
        self.assertEqual(self.files(), ["nowplaying-airplay.json"])  # art removed, no tmp left

    def test_chunking_any_boundary(self):
        stream = item("ssnc", "pbeg") + track("T1", "A1", "B1") + track("T2", "A2", "B2", art=False)
        for n in (1, 7, 100, 4096):
            self.setUp()
            self.feed(stream, chunk=n)
            d = self.doc()
            self.assertEqual((d["state"], d["title"], d["artist"]), ("playing", "T2", "A2"), n)
            self.assertEqual(d["art"], "", n)  # stale art dropped for the art-less new track
            self.assertEqual(self.p.dropped, 0)

    def test_malformed(self):
        good = item("ssnc", "pbeg") + track("Ok", "Ar", "Al")
        garbage = (b"junk\x00\xff<item><type>zzzz</type><code>6d696e6d</code><length>1</length></item>"
                   b"<item><type>636f7265</type><code>6d696e6d</code><length>3</length>"
                   b"<data encoding=\"base64\">!!!notb64</data></item>"
                   b"<item><type>636f7265</type><code>6d696e6d</code><length>3</length>\n<data enc"  # truncated
                   b"<itemx></item></item>")
        self.feed(garbage + good)
        d = self.doc()
        self.assertEqual((d["state"], d["title"]), ("playing", "Ok"))
        self.assertGreaterEqual(self.p.dropped, 3)
        json.dumps(d)

    def test_pipe_cut_mid_item(self):
        self.feed(item("ssnc", "pbeg"))
        half = track("X", "Y", "Z")
        self.feed(half[: len(half) // 2])
        self.p = am.ItemParser()  # reconnect = fresh parser
        self.st.stopped()
        self.assertEqual(self.doc()["state"], "stopped")
        self.feed(item("ssnc", "pbeg") + track("N", "M", "L"))
        self.assertEqual(self.doc()["title"], "N")

    def test_runaway_garbage_bounded(self):
        self.feed(b"<item>" + b"A" * (am.MAX_ITEM + 10))
        self.assertLess(len(self.p.buf), am.MAX_ITEM + 20)
        self.feed(item("ssnc", "pbeg"))
        self.assertEqual(self.doc()["state"], "playing")

    def test_atomic_reader_never_sees_partial(self):
        path = os.path.join(self.d, "nowplaying-airplay.json")
        self.feed(item("ssnc", "pbeg"))
        stop = threading.Event()
        bad = []

        def reader():
            while not stop.is_set():
                try:
                    with open(path) as f:
                        json.loads(f.read())
                except FileNotFoundError:
                    bad.append("missing")
                except ValueError as e:
                    bad.append(str(e))
        th = threading.Thread(target=reader); th.start()
        for i in range(400):
            self.feed(track("Title %d" % i, "A", "B", art=bool(i % 2)))
        stop.set(); th.join()
        self.assertEqual(bad, [])
        self.assertFalse([f for f in self.files() if f.startswith(".tmp")])


if __name__ == "__main__":
    unittest.main()
