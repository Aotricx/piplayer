import json, os, sys, tempfile, unittest
sys.path[:0] = [os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "bin"), os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")]
import bt_nowplaying as bn  # noqa: E402

DEV = "/org/bluez/hci0/dev_AA"
PL = DEV + "/player0"


class T(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.t = [500.0]
        self.tr = bn.Tracker(self.d, clock=lambda: self.t[0])
        self.tr.device_update(DEV, {"Alias": "Alex's Phone", "Connected": True})

    def doc(self):
        with open(os.path.join(self.d, "nowplaying-bluetooth.json")) as f:
            return json.load(f)

    def test_norm(self):
        self.assertEqual(bn.norm_status("forward-seek"), "playing")
        self.assertEqual(bn.norm_status("Paused"), "paused")
        self.assertEqual(bn.norm_status("error"), "stopped")
        self.assertEqual(bn.norm_status(None), "stopped")
        self.assertEqual(bn.norm_track({"Title": " T ", "Artist": None, "Duration": 5}), ("T", "", ""))
        self.assertEqual(bn.norm_track("garbage"), ("", "", ""))

    def test_player_flow(self):
        self.tr.player_update(PL, {"Device": DEV, "Status": "playing",
                                   "Track": {"Title": "Song", "Artist": "Band", "Album": "LP"}})
        self.assertTrue(self.tr.publish())
        d = self.doc()
        self.assertEqual((d["source"], d["state"], d["title"], d["artist"], d["album"], d["art"]),
                         ("bluetooth", "playing", "Song", "Band", "LP", ""))
        self.assertEqual(d["updated"], 500.0)
        self.assertFalse(self.tr.publish())  # unchanged -> no rewrite
        self.t[0] = 501.0
        self.tr.player_update(PL, {"Status": "paused"})
        self.tr.publish()
        self.assertEqual((self.doc()["state"], self.doc()["title"]), ("paused", "Song"))
        self.tr.device_update(DEV, {"Connected": False})
        self.tr.device_remove(DEV)
        self.tr.publish()
        self.assertEqual(self.doc()["state"], "stopped")
        self.assertEqual(self.doc()["title"], "")

    def test_transport_fallback(self):
        self.tr.transport_update(DEV + "/fd0", {"State": "active"})
        self.tr.publish()
        d = self.doc()
        self.assertEqual((d["state"], d["artist"]), ("playing", "Alex's Phone"))
        self.tr.transport_update(DEV + "/fd0", {"State": "idle"})
        self.tr.publish()
        self.assertEqual(self.doc()["state"], "stopped")

    def test_player_without_track(self):
        self.tr.player_update(PL, {"Status": "playing"})
        self.tr.publish()
        self.assertEqual(self.doc()["title"], "Bluetooth audio")

    def test_two_players_prefers_playing(self):
        self.tr.player_update(PL, {"Status": "playing", "Track": {"Title": "A"}})
        self.tr.player_update(DEV + "/player1", {"Status": "paused", "Track": {"Title": "B"}})
        self.tr.publish()
        self.assertEqual(self.doc()["title"], "A")

    def test_no_tmp_left(self):
        self.tr.publish(force=True)
        self.assertEqual([f for f in os.listdir(self.d)], ["nowplaying-bluetooth.json"])


if __name__ == "__main__":
    unittest.main()
