#!/usr/bin/python3
"""Fake org.bluez on the system bus + scripted scenario that drives the real
bt_agent.py / bt_nowplaying.py. Container-only integration test (no hardware).
Run as root (only root may own org.bluez), with both daemons running as `player`.
"""
import json, os, sys, time
import dbus, dbus.mainloop.glib, dbus.service
from gi.repository import GLib

PROPS = "org.freedesktop.DBus.Properties"
ADP, DEV, PLY, AM = "org.bluez.Adapter1", "org.bluez.Device1", "org.bluez.MediaPlayer1", "org.bluez.AgentManager1"
A_PATH, D_PATH, P_PATH = "/org/bluez/hci0", "/org/bluez/hci0/dev_AA_BB", "/org/bluez/hci0/dev_AA_BB/player0"
NP = "/run/user/1000/piplayer/nowplaying-bluetooth.json"
failures = []


def check(name, cond, extra=""):
    print(("PASS " if cond else "FAIL ") + name, extra)
    if not cond:
        failures.append(name)


class Obj(dbus.service.Object):
    def __init__(self, bus, path, ifaces):
        super().__init__(bus, path)
        self.ifaces = ifaces

    @dbus.service.method(PROPS, in_signature="ss", out_signature="v")
    def Get(self, i, n):
        return self.ifaces[i][n]

    @dbus.service.method(PROPS, in_signature="ssv", out_signature="")
    def Set(self, i, n, v):
        self.ifaces[i][n] = v
        self.PropertiesChanged(i, {n: v}, [])

    @dbus.service.method(PROPS, in_signature="s", out_signature="a{sv}")
    def GetAll(self, i):
        return self.ifaces[i]

    @dbus.service.signal(PROPS, signature="sa{sv}as")
    def PropertiesChanged(self, i, ch, inv):
        pass

    def change(self, i, d):
        self.ifaces[i].update(d)
        self.PropertiesChanged(i, d, [])


class Root(dbus.service.Object):
    def __init__(self, bus, objs):
        super().__init__(bus, "/")
        self.objs = objs

    @dbus.service.method("org.freedesktop.DBus.ObjectManager", out_signature="a{oa{sa{sv}}}")
    def GetManagedObjects(self):
        return {dbus.ObjectPath(p): o.ifaces for p, o in self.objs.items()}

    @dbus.service.signal("org.freedesktop.DBus.ObjectManager", signature="oa{sa{sv}}")
    def InterfacesAdded(self, p, i):
        pass


class Mgr(dbus.service.Object):
    registered = None
    default = None

    sender = None

    @dbus.service.method(AM, in_signature="os", sender_keyword="sender")
    def RegisterAgent(self, path, cap, sender=None):
        Mgr.registered = (str(path), str(cap))
        Mgr.sender = sender

    @dbus.service.method(AM, in_signature="o")
    def RequestDefaultAgent(self, path):
        Mgr.default = str(path)


def main():
    dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
    bus = dbus.SystemBus()
    name = dbus.service.BusName("org.bluez", bus)
    S, B, U = dbus.String, dbus.Boolean, dbus.UInt32
    adapter = Obj(bus, A_PATH, {ADP: {"Alias": S("raspberrypi"), "Powered": B(False), "Pairable": B(False),
                                       "Discoverable": B(False), "PairableTimeout": U(180), "DiscoverableTimeout": U(180)}})
    device = Obj(bus, D_PATH, {DEV: {"Alias": S("Test Phone"), "Paired": B(False), "Trusted": B(False), "Connected": B(False)}})
    Mgr(bus, "/org/bluez")
    root = Root(bus, {A_PATH: adapter, D_PATH: device})
    state = {}

    def step1():  # agent should have registered + configured adapter
        a = adapter.ifaces[ADP]
        check("agent registered NoInputNoOutput+default", Mgr.registered == ("/org/piplayer/agent", "NoInputNoOutput") and Mgr.default == "/org/piplayer/agent", str(Mgr.registered))
        check("adapter alias from PIPLAYER_NAME", str(a["Alias"]) == "PiPlayer", str(a["Alias"]))
        check("adapter powered/pairable/discoverable forever",
              all(bool(a[k]) for k in ("Powered", "Pairable", "Discoverable")) and int(a["DiscoverableTimeout"]) == 0 and int(a["PairableTimeout"]) == 0)
        agent = dbus.Interface(bus.get_object(bus.get_unique_name() and "org.piplayer.agentowner" or "", "/"), "x") if False else None
        return False

    results = {}

    def call_agent(tag, method, *args):
        o = bus.get_object(Mgr.sender, "/org/piplayer/agent", introspect=False)
        dbus.Interface(o, "org.bluez.Agent1").get_dbus_method(method)(
            *args, reply_handler=lambda *a, t=tag: results.__setitem__(t, "ok"),
            error_handler=lambda e, t=tag: results.__setitem__(t, str(e)))
        return
        results[tag] = "no agent"

    def step2():
        call_agent("hid", "AuthorizeService", dbus.ObjectPath(D_PATH), "00001124-0000-1000-8000-00805f9b34fb")
        call_agent("a2dp", "AuthorizeService", dbus.ObjectPath(D_PATH), "0000110d-0000-1000-8000-00805f9b34fb")
        return False

    def step2b():
        check("HID service rejected", "Rejected" in results.get("hid", ""), results.get("hid", "")[:80])
        check("A2DP service authorised + device trusted", results.get("a2dp") == "ok" and bool(device.ifaces[DEV]["Trusted"]), str(results))
        device.change(DEV, {"Trusted": B(False)})
        call_agent("conf", "RequestConfirmation", dbus.ObjectPath(D_PATH), U(123456))
        return False

    def step2c():
        check("RequestConfirmation accepts + trusts", results.get("conf") == "ok" and bool(device.ifaces[DEV]["Trusted"]), str(results))
        device.change(DEV, {"Trusted": B(False), "Paired": B(True)})
        return False

    def step3():
        check("trust-on-pair (Paired signal)", bool(device.ifaces[DEV]["Trusted"]))
        device.change(DEV, {"Connected": B(True)})
        player = Obj(bus, P_PATH, {PLY: {"Device": dbus.ObjectPath(D_PATH), "Status": S("playing"),
                                         "Track": dbus.Dictionary({"Title": S("Blue Song"), "Artist": S("Blue Band"), "Album": S("Blue LP")}, signature="sv")}})
        root.objs[P_PATH] = player
        root.InterfacesAdded(P_PATH, player.ifaces)
        state["player"] = player
        return False

    def step4():
        d = json.load(open(NP))
        check("np playing from AVRCP", (d["state"], d["title"], d["artist"], d["album"]) == ("playing", "Blue Song", "Blue Band", "Blue LP"), str(d))
        state["player"].change(PLY, {"Status": S("paused")})
        return False

    def step5():
        check("np paused", json.load(open(NP))["state"] == "paused")
        state["player"].change(PLY, {"Track": dbus.Dictionary({"Title": S("Next")}, signature="sv"), "Status": S("playing")})
        return False

    def step6():
        d = json.load(open(NP))
        check("np track change", (d["state"], d["title"]) == ("playing", "Next"), str(d))
        device.change(DEV, {"Connected": B(False)})
        return False

    def step7():
        check("np stopped on disconnect", json.load(open(NP))["state"] == "stopped")
        a = adapter.ifaces[ADP]
        adapter.change(ADP, {"Powered": B(False), "Discoverable": B(False)})  # something flips it
        return False

    def step8():
        a = adapter.ifaces[ADP]
        check("agent self-heals adapter props", bool(a["Powered"]) and bool(a["Discoverable"]))
        print("RESULT", "FAIL" if failures else "OK")
        loop.quit()
        return False

    for t, fn in ((4, step1), (5, step2), (6, step2b), (7, step2c), (8, step3), (10, step4), (11, step5), (13, step6), (15, step7), (18, step8)):
        GLib.timeout_add_seconds(t, lambda f=fn: f())
    loop = GLib.MainLoop()
    loop.run()
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
