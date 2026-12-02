import html
import http.server
import json
import os
import tempfile
import threading
import unittest

import _common as c
import upnp_meta as um
import upnp_client as up

ART = "http://192.168.1.5:9000/cover.jpg"
DEFAULT = object()


def didl(title="Title", artist="Artist", album="Album", art=ART):
    return ('<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
            'xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
            '<item id="1" parentID="0" restricted="1"><dc:title>%s</dc:title><upnp:artist>%s</upnp:artist>'
            '<upnp:album>%s</upnp:album><upnp:albumArtURI>%s</upnp:albumArtURI>'
            '<upnp:class>object.item.audioItem.musicTrack</upnp:class></item></DIDL-Lite>'
            % (html.escape(title), html.escape(artist), html.escape(album), html.escape(art)))


class Base(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.t = [10.0]
        self.fetch = c.fetcher({ART: c.JPEG})
        self.st = um.UpnpState(self.d, clock=lambda: self.t[0], fetch=self.fetch, threaded=False)

    def up(self, state, uri="http://h/a/Some%20Song.mp3", meta=DEFAULT):
        self.t[0] += 1
        self.st.update(state, uri, didl() if meta is DEFAULT else meta)

    def doc(self):
        with open(os.path.join(self.d, "nowplaying-upnp.json")) as f:
            return json.load(f)


class T(Base):
    def test_flow(self):
        self.up("PLAYING")
        d = self.doc()
        self.assertEqual((d["source"], d["state"], d["title"], d["artist"], d["album"]),
                         ("upnp", "playing", "Title", "Artist", "Album"))
        self.assertEqual(d["art"], os.path.join(self.d, "art-upnp.jpg"))
        self.up("PAUSED_PLAYBACK")
        self.assertEqual(self.doc()["state"], "paused")
        self.up("TRANSITIONING")  # keeps the old state
        self.assertEqual(self.doc()["state"], "paused")
        self.up("STOPPED", uri="")
        d = self.doc()
        self.assertEqual((d["state"], d["title"], d["art"]), ("stopped", "", ""))
        self.assertFalse(os.path.exists(os.path.join(self.d, "art-upnp.jpg")))
        self.up("NO_MEDIA_PRESENT", uri="", meta="")
        self.assertEqual(self.doc()["state"], "stopped")

    def test_transitioning_from_stopped_shows_loading_track(self):
        self.up("TRANSITIONING")
        self.assertEqual(self.doc()["state"], "playing")

    def test_no_metadata_falls_back_to_filename(self):
        self.up("PLAYING", uri="http://h/music/Some%20Song.flac?token=secret", meta="")
        d = self.doc()
        self.assertEqual((d["title"], d["artist"], d["art"]), ("Some Song", "", ""))
        self.up("PLAYING", uri="http://h/music/Some%20Song.flac?token=secret", meta="NOT_IMPLEMENTED")
        self.assertEqual(self.doc()["title"], "Some Song")

    def test_garbage_metadata(self):
        for g in ["<<<", "<?xml", None, 5, "<!DOCTYPE x [<!ENTITY a \"b\">]><x/>", "\x00\x01",
                  "<DIDL-Lite><item/></DIDL-Lite>", "x" * 400000]:
            self.up("PLAYING", uri="http://h/x.mp3", meta=g)
            d = self.doc()
            self.assertEqual((d["state"], d["title"]), ("playing", "x"))
        for bad_state in [None, 5, "WEIRD", ""]:
            self.st.update(bad_state, "http://h/x.mp3", "")
        self.assertEqual(self.doc()["state"], "playing")

    def test_multiple_artists_and_unchanged_not_rewritten(self):
        m = didl().replace("</item>", "<upnp:artist>Two</upnp:artist><upnp:artist>Artist</upnp:artist></item>")
        self.up("PLAYING", meta=m)
        self.assertEqual(self.doc()["artist"], "Artist, Two")
        u = self.doc()["updated"]
        self.t[0] += 5
        self.st.update("PLAYING", "http://h/a/Some%20Song.mp3", m)
        self.assertEqual(self.doc()["updated"], u)
        self.assertEqual(self.fetch.calls, [ART])

    def test_new_track_new_art(self):
        self.up("PLAYING")
        self.up("PLAYING", uri="http://h/2.mp3", meta=didl(title="Two", art="http://h/none.jpg"))
        d = self.doc()
        self.assertEqual((d["title"], d["art"]), ("Two", ""))  # old cover not shown for the new track

    def test_disconnect(self):
        self.up("PLAYING")
        self.st.disconnected()
        self.assertEqual(self.doc()["state"], "stopped")


class Client(unittest.TestCase):
    def test_local_hosts_always_includes_loopback_last(self):
        h = up.local_hosts()
        self.assertEqual(h[-1], "127.0.0.1")

    def test_parse_didl_entities_decoded(self):
        m = up.parse_didl(didl(title="Rock & Roll <3", artist="AB/CD"))
        self.assertEqual((m["title"], m["artist"]), ("Rock & Roll <3", "AB/CD"))

    def test_find_and_soap_against_fake_renderer(self):
        state = {"s": "PLAYING"}
        meta = didl()

        class H(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path != "/description.xml":
                    self.send_error(404)
                    return
                body = ('<?xml version="1.0"?><root xmlns="urn:schemas-upnp-org:device-1-0"><device>'
                        '<UDN>uuid:abc-123</UDN><serviceList><service>'
                        '<serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>'
                        '<controlURL>/upnp/control/rendertransport1</controlURL></service></serviceList>'
                        '</device></root>').encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_POST(self):
                n = int(self.headers["Content-Length"])
                req = self.rfile.read(n).decode()
                act = self.headers["SOAPAction"].strip('"').split("#")[1]
                assert act in req
                if act == "GetTransportInfo":
                    inner = "<CurrentTransportState>%s</CurrentTransportState>" % state["s"]
                elif act == "GetPositionInfo":
                    inner = "<TrackURI>http://h/x.mp3</TrackURI><TrackMetaData>%s</TrackMetaData>" % html.escape(meta)
                else:
                    state["s"] = "PAUSED_PLAYBACK"
                    inner = ""
                body = ('<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>'
                        '<u:%sResponse xmlns:u="%s">%s</u:%sResponse></s:Body></s:Envelope>'
                        % (act, up.AVT, inner, act)).encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *a):
                pass

        srv = http.server.HTTPServer(("127.0.0.1", 0), H)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        port = srv.server_address[1]
        try:
            self.assertIsNone(up.find_control_url("other-uuid", port, scan=2, hosts=["127.0.0.1"]))
            ctl = up.find_control_url("abc-123", port - 1, scan=4, hosts=["127.0.0.1"])  # scans past a bumped port
            self.assertEqual(ctl, "http://127.0.0.1:%d/upnp/control/rendertransport1" % port)
            d = tempfile.mkdtemp()
            st = um.UpnpState(d, fetch=c.fetcher({ART: c.JPEG}), threaded=False)
            um.poll(st, ctl)
            with open(os.path.join(d, "nowplaying-upnp.json")) as f:
                got = json.load(f)
            self.assertEqual((got["state"], got["title"], got["album"]), ("playing", "Title", "Album"))
            up.soap(ctl, "Pause", {"InstanceID": "0"})
            um.poll(st, ctl)
            with open(os.path.join(d, "nowplaying-upnp.json")) as f:
                self.assertEqual(json.load(f)["state"], "paused")
        finally:
            srv.shutdown()


if __name__ == "__main__":
    unittest.main()
