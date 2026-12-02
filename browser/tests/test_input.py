"""Unit tests for piplayer-input (decision logic, device classification, real uinput devices).
Run:  python3 -m unittest -v test_input      (uinput tests skip when /dev/uinput is unavailable)"""
import json
import os
import shutil
import tempfile
import threading
import time
import unittest

from _load import load

M = load("piplayer-input")
KEYS_KB = [M.KEY_A, M.KEY_Z, M.KEY_ENTER, M.KEY_SPACE, M.KEY_LEFTCTRL, M.KEY_LEFTALT, M.KEY_BACKSPACE]


class Clock:
    def __init__(self): self.t = 1000.0
    def __call__(self): return self.t
    def adv(self, s): self.t += s


class DeciderTests(unittest.TestCase):
    def setUp(self):
        self.mode = "orb"
        self.clk = Clock()
        self.d = M.Decider(mode_fn=lambda: self.mode, clock=self.clk, holdoff=1.5, min_gap=3.0)
        self.clk.adv(5)   # past the start-up quiet period

    def test_any_key_in_orb_mode_starts_browser(self):
        self.assertEqual(self.d.key(M.KEY_A, 1), "browser")

    def test_key_release_and_repeat_do_not_trigger(self):
        self.assertIsNone(self.d.key(M.KEY_A, 0))
        self.assertIsNone(self.d.key(M.KEY_A, 2))

    def test_click_starts_browser_but_wheel_or_other_buttons_do_not(self):
        self.assertEqual(self.d.click(M.BTN_LEFT, 1), "browser")
        self.clk.adv(10)
        self.assertIsNone(self.d.click(0x113, 1))     # BTN_SIDE
        self.assertIsNone(self.d.click(M.BTN_LEFT, 0))

    def test_quiet_period_after_start(self):
        d = M.Decider(mode_fn=lambda: "orb", clock=self.clk, holdoff=1.5)
        self.assertIsNone(d.key(M.KEY_A, 1))          # only just started: ignore
        self.clk.adv(2)
        self.assertEqual(d.key(M.KEY_A, 1), "browser")

    def test_rate_limit(self):
        self.assertEqual(self.d.key(M.KEY_A, 1), "browser")
        self.clk.adv(1)
        self.assertIsNone(self.d.key(M.KEY_A, 1))     # mashing keys while systemd switches
        self.clk.adv(3)
        self.assertEqual(self.d.key(M.KEY_A, 1), "browser")

    def test_browser_mode_ignores_ordinary_keys(self):
        self.mode = "browser"
        self.clk.adv(5)
        self.assertIsNone(self.d.key(M.KEY_A, 1))
        self.assertIsNone(self.d.click(M.BTN_LEFT, 1))

    def test_emergency_chord_in_browser_mode(self):
        self.mode = "browser"
        self.d.key(M.KEY_A, 0)                        # observe the mode change
        self.clk.adv(5)
        self.assertIsNone(self.d.key(M.KEY_LEFTCTRL, 1))
        self.assertIsNone(self.d.key(M.KEY_LEFTALT, 1))
        self.assertEqual(self.d.key(M.KEY_BACKSPACE, 1), "orb")

    def test_backspace_alone_or_with_one_modifier_does_nothing(self):
        self.mode = "browser"
        self.d.key(M.KEY_A, 0); self.clk.adv(5)
        self.assertIsNone(self.d.key(M.KEY_BACKSPACE, 1))
        self.d.key(M.KEY_LEFTCTRL, 1)
        self.assertIsNone(self.d.key(M.KEY_BACKSPACE, 1))

    def test_no_bounce_back_after_leaving_browser_mode(self):
        # Ctrl+F9 pressed in the browser -> orb mode; a key still held / released must not re-enter.
        self.mode = "browser"; self.d.key(M.KEY_A, 0); self.clk.adv(5)
        self.mode = "orb"
        self.assertIsNone(self.d.key(M.KEY_LEFTCTRL, 1))      # inside holdoff right after the flip
        self.clk.adv(2)
        self.assertEqual(self.d.key(M.KEY_A, 1), "browser")


class ClassifyTests(unittest.TestCase):
    def test_keyboard(self):
        self.assertEqual(M.classify({M.EV_KEY: KEYS_KB}), (True, False))

    def test_mouse(self):
        self.assertEqual(M.classify({M.EV_KEY: [M.BTN_LEFT, M.BTN_RIGHT], M.EV_REL: [M.REL_X, M.REL_Y]}), (False, True))

    def test_power_button_cec_remote_and_media_keys_are_ignored(self):
        self.assertEqual(M.classify({M.EV_KEY: [116]}), (False, False))                      # KEY_POWER
        self.assertEqual(M.classify({M.EV_KEY: [103, 108, 105, 106, M.KEY_ENTER]}), (False, False))  # CEC remote
        self.assertEqual(M.classify({M.EV_KEY: [164, 165, 163, 115, 114]}), (False, False))  # consumer control

    def test_keyboard_mouse_combo(self):
        self.assertEqual(M.classify({M.EV_KEY: KEYS_KB + [M.BTN_LEFT], M.EV_REL: [M.REL_X, M.REL_Y]}), (True, True))


class FakeDev:
    """An InputDevice stand-in backed by a pipe: write a byte to the pipe, read() yields queued events."""
    def __init__(self, name, caps):
        self.name, self._caps, self.queue = name, caps, []
        self.r, self.w = os.pipe()
        os.set_blocking(self.r, False)
        self.fd = self.r

    def capabilities(self): return self._caps
    def push(self, *evs): self.queue += evs; os.write(self.w, b"x")

    def read(self):
        try:
            os.read(self.r, 64)
        except BlockingIOError:
            raise
        evs, self.queue = self.queue, []
        return iter(evs)

    def close(self):
        for fd in (self.r, self.w):
            try: os.close(fd)
            except OSError: pass


class Ev:
    def __init__(self, t, c, v): self.type, self.code, self.value = t, c, v


class ListenerTests(unittest.TestCase):
    """The real Listener loop pieces against fake devices (no kernel involvement)."""
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        os.environ["PIPLAYER_NP_DIR"] = self.tmp
        self.mode = "orb"
        self.calls = []
        dec = M.Decider(mode_fn=lambda: self.mode, holdoff=0.0, min_gap=0.0)
        time.sleep(0.01)
        self.lst = M.Listener(decider=dec, spawn=self.calls.append)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)
        os.environ.pop("PIPLAYER_NP_DIR", None)

    def add(self, dev, kb, ptr):
        self.lst.devs["/fake/" + dev.name] = (dev, kb, ptr)
        self.lst.sel.register(dev.fd, __import__("selectors").EVENT_READ, "/fake/" + dev.name)

    def pump(self):
        for key, _ in self.lst.sel.select(timeout=0.2):
            self.lst.handle(key.data)

    def test_keyboard_press_switches_and_mouse_motion_is_ignored(self):
        kb = FakeDev("kbd", {M.EV_KEY: KEYS_KB}); ms = FakeDev("mouse", {M.EV_KEY: [M.BTN_LEFT], M.EV_REL: [0, 1]})
        self.add(kb, True, False); self.add(ms, False, True)
        ms.push(Ev(M.EV_REL, 0, 5), Ev(M.EV_SYN, 0, 0)); self.pump()
        self.assertEqual(self.calls, [])
        kb.push(Ev(M.EV_KEY, M.KEY_A, 1)); self.pump()
        self.assertEqual(self.calls, ["browser"])
        ms.push(Ev(M.EV_KEY, M.BTN_LEFT, 1)); self.pump()
        self.assertEqual(self.calls, ["browser", "browser"])

    def test_first_key_long_after_leaving_browser_mode_is_not_swallowed(self):
        self.lst.dec = M.Decider(mode_fn=lambda: self.mode, holdoff=0.2, min_gap=0.0)
        kb = FakeDev("kbd", {M.EV_KEY: KEYS_KB}); self.add(kb, True, False)
        self.mode = "browser"
        kb.push(Ev(M.EV_KEY, M.KEY_A, 1), Ev(M.EV_KEY, M.KEY_A, 0)); self.lst.step(0.2)   # typing in the browser
        self.mode = "orb"                                  # browser closed; nobody touches anything
        end = time.monotonic() + 0.6
        while time.monotonic() < end:
            self.lst.step(0.05)
        kb.push(Ev(M.EV_KEY, M.KEY_A, 1)); self.lst.step(0.2)
        self.assertEqual(self.calls, ["browser"])

    def test_key_right_after_leaving_browser_mode_is_ignored(self):
        self.lst.dec = M.Decider(mode_fn=lambda: self.mode, holdoff=5.0, min_gap=0.0)
        self.lst.dec.quiet_until = 0
        kb = FakeDev("kbd", {M.EV_KEY: KEYS_KB}); self.add(kb, True, False)
        self.mode = "browser"; self.lst.step(0.01)
        self.mode = "orb"; self.lst.step(0.01)
        kb.push(Ev(M.EV_KEY, M.KEY_A, 1)); self.lst.step(0.2)
        self.assertEqual(self.calls, [])

    def test_unplugged_keyboard_does_not_leave_modifiers_held(self):
        self.mode = "browser"
        self.lst.dec = M.Decider(mode_fn=lambda: self.mode, holdoff=0.0, min_gap=0.0)
        time.sleep(0.01)
        a = FakeDev("kbd-a", {M.EV_KEY: KEYS_KB}); self.add(a, True, False)
        a.push(Ev(M.EV_KEY, M.KEY_LEFTCTRL, 1), Ev(M.EV_KEY, M.KEY_LEFTALT, 1)); self.lst.step(0.2)
        self.lst.drop("/fake/kbd-a")                       # pulled out while "held"
        b = FakeDev("kbd-b", {M.EV_KEY: KEYS_KB}); self.add(b, True, False)
        b.push(Ev(M.EV_KEY, M.KEY_BACKSPACE, 1)); self.lst.step(0.2)
        self.assertEqual(self.calls, [])

    def test_publish_state_writes_input_json(self):
        self.add(FakeDev("kbd", {M.EV_KEY: KEYS_KB}), True, False)
        self.lst.publish_state()
        doc = json.load(open(os.path.join(self.tmp, "input.json")))
        self.assertEqual((doc["keyboard"], doc["pointer"]), (True, False))
        self.lst.drop("/fake/kbd")
        self.lst.publish_state()
        doc = json.load(open(os.path.join(self.tmp, "input.json")))
        self.assertEqual((doc["keyboard"], doc["pointer"]), (False, False))

    def test_unplugged_device_is_dropped_not_fatal(self):
        kb = FakeDev("kbd", {M.EV_KEY: KEYS_KB}); self.add(kb, True, False)
        kb.read = lambda: (_ for _ in ()).throw(OSError(19, "No such device"))
        os.write(kb.w, b"x"); self.pump()
        self.assertNotIn("/fake/kbd", self.lst.devs)

    def test_rescan_with_empty_or_missing_dev_dir(self):
        M.DEV_DIR = os.path.join(self.tmp, "nope")
        self.lst.rescan()
        self.assertEqual(self.lst.devs, {})


def make_node(ui, devdir):
    """Containers have a static /dev: mknod the new uinput device's event node into devdir."""
    time.sleep(0.2)
    for ev in sorted(os.listdir("/sys/class/input")):
        base = os.path.join("/sys/class/input", ev)
        if ev.startswith("event") and open(os.path.join(base, "device", "name")).read().strip() == ui.name:
            major, minor = open(os.path.join(base, "dev")).read().strip().split(":")
            path = os.path.join(devdir, ev)
            if not os.path.exists(path):
                os.mknod(path, 0o660 | 0o020000, os.makedev(int(major), int(minor)))
            return path
    raise RuntimeError("no event node for " + ui.name)


@unittest.skipUnless(os.path.exists("/dev/uinput") and os.access("/dev/uinput", os.W_OK) and os.geteuid() == 0
                     and os.environ.get("PIPLAYER_TEST_UINPUT") == "1",
                     "opt-in: PIPLAYER_TEST_UINPUT=1, root, /dev/uinput (virtual input devices can destabilise VM kernels)")
class UinputTests(unittest.TestCase):
    """Real kernel devices: a virtual keyboard + mouse, the real Listener, a fake mode switch."""

    def setUp(self):
        import evdev
        from evdev import UInput, ecodes as e
        self.evdev, self.e = evdev, e
        self.tmp = tempfile.mkdtemp()
        self.devdir = os.path.join(self.tmp, "dev-input"); os.makedirs(self.devdir)
        self.mode_dir = os.path.join(self.tmp, "browser-mode")
        self.np = os.path.join(self.tmp, "np")
        os.environ["PIPLAYER_NP_DIR"] = self.np
        M.DEV_DIR, M.MODE_DIR = self.devdir, self.mode_dir
        self.kb = UInput({e.EV_KEY: [e.KEY_A, e.KEY_Z, e.KEY_ENTER, e.KEY_SPACE, e.KEY_LEFTCTRL, e.KEY_LEFTALT,
                                      e.KEY_BACKSPACE]}, name="pp-test-kbd")
        self.ms = UInput({e.EV_KEY: [e.BTN_LEFT, e.BTN_RIGHT], e.EV_REL: [e.REL_X, e.REL_Y]}, name="pp-test-mouse")
        self.kb_node = make_node(self.kb, self.devdir)
        self.ms_node = make_node(self.ms, self.devdir)
        self.calls = []
        dec = M.Decider(mode_fn=M.current_mode, holdoff=0.0, min_gap=0.3)
        self.lst = M.Listener(decider=dec, spawn=self.calls.append)

    def tearDown(self):
        for u in (self.kb, self.ms):
            try: u.close()
            except Exception: pass
        shutil.rmtree(self.tmp, ignore_errors=True)
        os.environ.pop("PIPLAYER_NP_DIR", None)

    def pump(self, secs=0.6):
        end = time.monotonic() + secs
        while time.monotonic() < end:
            for key, _ in self.lst.sel.select(timeout=0.05):
                if key.data in self.lst.devs:
                    self.lst.handle(key.data)

    def state(self):
        with open(os.path.join(self.np, "input.json")) as f:
            d = json.load(f)
        return d["keyboard"], d["pointer"]

    def test_detects_devices_publishes_input_json_and_switches(self):
        e = self.e
        self.lst.rescan()
        self.assertEqual({d[0].name for d in self.lst.devs.values()}, {"pp-test-kbd", "pp-test-mouse"})
        self.assertEqual(self.state(), (True, True))
        # key press -> "browser"
        self.kb.write(e.EV_KEY, e.KEY_A, 1); self.kb.write(e.EV_KEY, e.KEY_A, 0); self.kb.syn()
        self.pump()
        self.assertEqual(self.calls, ["browser"])
        # mouse motion never triggers; a click does
        self.calls.clear(); time.sleep(0.4)
        for _ in range(50):
            self.ms.write(e.EV_REL, e.REL_X, 3); self.ms.syn()
        self.pump(0.3)
        self.assertEqual(self.calls, [])
        self.ms.write(e.EV_KEY, e.BTN_LEFT, 1); self.ms.syn(); self.ms.write(e.EV_KEY, e.BTN_LEFT, 0); self.ms.syn()
        self.pump()
        self.assertEqual(self.calls, ["browser"])
        # browser mode: plain keys do nothing, Ctrl+Alt+Backspace -> orb
        os.makedirs(self.mode_dir); self.calls.clear(); time.sleep(0.4)
        self.kb.write(e.EV_KEY, e.KEY_A, 1); self.kb.syn(); self.pump(0.3)
        self.assertEqual(self.calls, [])
        for k in (e.KEY_LEFTCTRL, e.KEY_LEFTALT, e.KEY_BACKSPACE):
            self.kb.write(e.EV_KEY, k, 1)
        self.kb.syn(); self.pump()
        self.assertEqual(self.calls, ["orb"])

    def test_unplug_updates_input_json(self):
        self.lst.rescan()
        self.assertEqual(self.state(), (True, True))
        self.kb.close()
        os.unlink(self.kb_node)
        self.lst.rescan()
        self.assertEqual(self.state(), (False, True))

    def test_non_input_devices_are_skipped(self):
        e = self.e
        pwr = self.evdev.UInput({e.EV_KEY: [e.KEY_POWER]}, name="pp-test-power")
        try:
            make_node(pwr, self.devdir)
            self.lst.rescan()
            self.assertNotIn("pp-test-power", {d[0].name for d in self.lst.devs.values()})
            pwr.write(e.EV_KEY, e.KEY_POWER, 1); pwr.syn(); self.pump(0.3)
            self.assertEqual(self.calls, [])
        finally:
            pwr.close()


if __name__ == "__main__":
    unittest.main()
