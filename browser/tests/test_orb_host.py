"""Unit tests for piplayer-orb-host (native messaging host of the Orb button) and for the
consistency of the extension manifest, host manifest and extension ID.
Run:  python3 -m unittest -v test_orb_host"""
import base64
import hashlib
import io
import json
import os
import stat
import struct
import subprocess
import sys
import tempfile
import unittest

from _load import load

M = load("piplayer-orb-host")
HERE = os.path.dirname(os.path.abspath(__file__))
BROWSER = os.path.join(HERE, "..")
HOST_BIN = os.path.join(BROWSER, "bin", "piplayer-orb-host")
ORIGIN = "chrome-extension://%s/" % M.EXTENSION_ID


def frame(obj):
    d = json.dumps(obj).encode()
    return struct.pack("=I", len(d)) + d


def unframe(b):
    (n,) = struct.unpack("=I", b[:4])
    assert len(b) == 4 + n, (n, len(b))
    return json.loads(b[4:])


def extension_id(key_b64):
    h = hashlib.sha256(base64.b64decode(key_b64)).hexdigest()[:32]
    return "".join(chr(ord("a") + int(c, 16)) for c in h)


class FramingTests(unittest.TestCase):
    def test_roundtrip(self):
        self.assertEqual(M.read_message(io.BytesIO(frame({"cmd": "show"}))), {"cmd": "show"})

    def test_eof(self):
        self.assertIsNone(M.read_message(io.BytesIO(b"")))

    def test_bad_input(self):
        for raw in (struct.pack("=I", 999999), struct.pack("=I", 10) + b"{", frame([1]), struct.pack("=I", 3) + b"{x}"):
            with self.assertRaises(ValueError):
                M.read_message(io.BytesIO(raw))

    def test_write(self):
        out = io.BytesIO(); M.write_message(out, {"ok": True})
        self.assertEqual(unframe(out.getvalue()), {"ok": True})


class HandleTests(unittest.TestCase):
    def test_show_runs_overlay_once(self):
        calls = []
        self.assertEqual(M.handle({"cmd": "show"}, lambda: calls.append(1) or 0), {"ok": True})
        self.assertEqual(len(calls), 1)

    def test_only_show_is_accepted(self):
        for cmd in ("toggle", "hide", "", None, "show; rm -rf /"):
            calls = []
            r = M.handle({"cmd": cmd}, lambda: calls.append(1) or 0)
            self.assertFalse(r["ok"]); self.assertEqual(calls, [])

    def test_failures_reported(self):
        self.assertFalse(M.handle({"cmd": "show"}, lambda: 3)["ok"])
        def boom(): raise FileNotFoundError("nope")
        self.assertIn("nope", M.handle({"cmd": "show"}, boom)["error"])


class MainTests(unittest.TestCase):
    def run_main(self, argv, raw):
        out = io.BytesIO(); calls = []
        rc = M.main(argv, io.BytesIO(raw), out, lambda: calls.append(1) or 0)
        return rc, out.getvalue(), calls

    def test_ok(self):
        rc, out, calls = self.run_main(["h", ORIGIN], frame({"cmd": "show"}))
        self.assertEqual((rc, unframe(out), len(calls)), (0, {"ok": True}, 1))

    def test_wrong_caller_refused(self):
        for argv in (["h"], ["h", "chrome-extension://" + "a" * 32 + "/"], ["h", "https://evil.example/"]):
            rc, out, calls = self.run_main(argv, frame({"cmd": "show"}))
            self.assertEqual((rc, out, calls), (1, b"", []))

    def test_garbage_gets_error_reply(self):
        rc, out, calls = self.run_main(["h", ORIGIN], struct.pack("=I", 999999))
        self.assertEqual(rc, 1); self.assertFalse(unframe(out)["ok"]); self.assertEqual(calls, [])


class SessionEnvTests(unittest.TestCase):
    def test_grace_and_runtime_dir(self):
        env = M.session_env({"WAYLAND_DISPLAY": "wayland-1", "PATH": "/bin"})
        self.assertEqual(env["WAYLAND_DISPLAY"], "wayland-1")
        self.assertEqual(env["PIPLAYER_OVERLAY_GRACE"], M.GRACE_SECONDS)
        self.assertIn("XDG_RUNTIME_DIR", env)


class SubprocessTests(unittest.TestCase):
    """Run the real script over real pipes, against a stub overlay that records its arguments."""
    def test_stub_overlay_gets_show(self):
        with tempfile.TemporaryDirectory() as d:
            log = os.path.join(d, "log"); stub = os.path.join(d, "overlay")
            with open(stub, "w") as f:
                f.write('#!/bin/sh\necho "$1 grace=$PIPLAYER_OVERLAY_GRACE" >> "%s"\n' % log)
            os.chmod(stub, os.stat(stub).st_mode | stat.S_IXUSR)
            env = dict(os.environ, PIPLAYER_OVERLAY_BIN=stub, WAYLAND_DISPLAY="wayland-0")
            p = subprocess.run([sys.executable, HOST_BIN, ORIGIN], input=frame({"cmd": "show"}),
                               capture_output=True, env=env, timeout=20)
            self.assertEqual(unframe(p.stdout), {"ok": True})
            with open(log) as f:
                self.assertEqual(f.read().strip(), "show grace=" + M.GRACE_SECONDS)


class ManifestTests(unittest.TestCase):
    def setUp(self):
        with open(os.path.join(BROWSER, "extension", "manifest.json")) as f: self.ext = json.load(f)
        with open(os.path.join(BROWSER, "config", "com.piplayer.orb.json")) as f: self.host = json.load(f)

    def test_extension_id_matches_key(self):
        self.assertEqual(extension_id(self.ext["key"]), M.EXTENSION_ID)

    def test_host_manifest(self):
        self.assertEqual(self.host["allowed_origins"], [ORIGIN])
        self.assertEqual(self.host["path"], "/opt/piplayer/browser/bin/piplayer-orb-host")
        self.assertEqual(self.host["type"], "stdio")
        self.assertRegex(self.host["name"], r"^[a-z0-9_.]+$")

    def test_extension_uses_that_host_and_permission(self):
        self.assertIn("nativeMessaging", self.ext["permissions"])
        with open(os.path.join(BROWSER, "extension", "background.js")) as f:
            self.assertIn("'%s'" % self.host["name"], f.read())

    def test_extension_files_exist(self):
        ext = os.path.join(BROWSER, "extension")
        for p in [self.ext["background"]["service_worker"]] + list(self.ext["icons"].values()) \
                + [s for c in self.ext["content_scripts"] for s in c["js"]]:
            self.assertTrue(os.path.isfile(os.path.join(ext, p)), p)


if __name__ == "__main__":
    unittest.main()
