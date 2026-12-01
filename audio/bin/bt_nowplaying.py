#!/usr/bin/python3
"""BlueZ AVRCP metadata -> nowplaying-bluetooth.json.

Watches org.bluez.MediaPlayer1 (phone's player, exposed by bluetoothd when an
AVRCP controller connection exists) and org.bluez.MediaTransport1 (A2DP stream
state, used as a fallback when the phone exposes no AVRCP player).
The parsing/derivation logic is pure (derive_doc) so it can be unit-tested
without D-Bus.
"""
import os
import signal
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import np_common  # noqa: E402

SOURCE = "bluetooth"
BLUEZ = "org.bluez"
PLAYER_IF = "org.bluez.MediaPlayer1"
TRANSPORT_IF = "org.bluez.MediaTransport1"
DEVICE_IF = "org.bluez.Device1"
OBJMGR_IF = "org.freedesktop.DBus.ObjectManager"
PROPS_IF = "org.freedesktop.DBus.Properties"


def norm_status(s):
    s = str(s or "").lower()
    if s in ("playing", "forward-seek", "reverse-seek"):
        return "playing"
    if s == "paused":
        return "paused"
    return "stopped"  # stopped, error, unknown


def norm_track(track):
    """MediaPlayer1.Track dict -> (title, artist, album). Tolerates junk."""
    def g(k):
        try:
            v = track.get(k, "")
        except AttributeError:
            return ""
        return str(v).strip() if v is not None else ""
    return g("Title"), g("Artist"), g("Album")


def derive_doc(players, transports, devices, now):
    """players: {path: {"status","track":(t,a,al),"device":path,"seq":n}}
    transports: {path: {"state": str, "device": path}}
    devices: {path: {"alias": str, "connected": bool}}
    Returns dict suitable for np_common.build_doc kwargs (state/title/...)."""
    live = {p: v for p, v in players.items()
            if devices.get(v.get("device"), {}).get("connected", True)}
    if live:
        # prefer a playing player, then the most recently changed one
        best = sorted(live.values(),
                      key=lambda v: (norm_status(v.get("status")) == "playing",
                                     v.get("seq", 0)))[-1]
        title, artist, album = best.get("track") or ("", "", "")
        state = norm_status(best.get("status"))
        if state != "stopped" and not title:
            # no track info yet: show who is playing
            title = "Bluetooth audio"
            artist = artist or devices.get(best.get("device"), {}).get("alias", "")
        return dict(state=state, title=title, artist=artist, album=album, art="")
    for t in transports.values():
        if t.get("state") == "active" and devices.get(t.get("device"), {}).get("connected", True):
            alias = devices.get(t.get("device"), {}).get("alias", "")
            return dict(state="playing", title="Bluetooth audio", artist=alias,
                        album="", art="")
    return dict(state="stopped", title="", artist="", album="", art="")


class Tracker:
    def __init__(self, directory=None, clock=None):
        import time
        self.dir = directory
        self.clock = clock or time.time
        self.players = {}
        self.transports = {}
        self.devices = {}
        self.seq = 0
        self.last = None

    # --- state updates (plain python values) ---
    def device_update(self, path, props):
        d = self.devices.setdefault(path, {"alias": "", "connected": False})
        if "Alias" in props:
            d["alias"] = str(props["Alias"])
        if "Connected" in props:
            d["connected"] = bool(props["Connected"])

    def player_update(self, path, props):
        self.seq += 1
        p = self.players.setdefault(path, {"status": "stopped", "track": ("", "", ""),
                                           "device": None, "seq": 0})
        if "Device" in props:
            p["device"] = str(props["Device"])
        elif p["device"] is None:
            p["device"] = path.rsplit("/", 1)[0]
        if "Status" in props:
            p["status"] = str(props["Status"])
        if "Track" in props:
            p["track"] = norm_track(props["Track"])
        p["seq"] = self.seq

    def player_remove(self, path):
        self.players.pop(path, None)

    def transport_update(self, path, props):
        t = self.transports.setdefault(path, {"state": "idle", "device": path.rsplit("/", 1)[0]})
        if "Device" in props:
            t["device"] = str(props["Device"])
        if "State" in props:
            t["state"] = str(props["State"])

    def transport_remove(self, path):
        self.transports.pop(path, None)

    def device_remove(self, path):
        self.devices.pop(path, None)
        for k in [k for k, v in self.players.items() if v.get("device") == path]:
            del self.players[k]
        for k in [k for k, v in self.transports.items() if v.get("device") == path]:
            del self.transports[k]

    def publish(self, force=False):
        doc = derive_doc(self.players, self.transports, self.devices, self.clock())
        key = (doc["state"], doc["title"], doc["artist"], doc["album"])
        if key == self.last and not force:
            return False
        self.last = key
        np_common.write_nowplaying(SOURCE, doc["state"], doc["title"], doc["artist"],
                                   doc["album"], doc["art"], updated=self.clock(),
                                   directory=self.dir)
        return True


def py(v):
    """dbus types -> plain python (recursively)."""
    import dbus
    if isinstance(v, dbus.Dictionary):
        return {str(k): py(x) for k, x in v.items()}
    if isinstance(v, (dbus.Array, list, tuple)):
        return [py(x) for x in v]
    if isinstance(v, dbus.Boolean):
        return bool(v)
    if isinstance(v, (dbus.String, dbus.ObjectPath)):
        return str(v)
    if isinstance(v, (dbus.Int16, dbus.Int32, dbus.Int64, dbus.UInt16, dbus.UInt32,
                      dbus.UInt64, dbus.Byte)):
        return int(v)
    return v


def main():
    import dbus
    import dbus.mainloop.glib
    from gi.repository import GLib

    dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
    bus = dbus.SystemBus()
    tr = Tracker()
    np_common.ensure_dir()
    tr.publish(force=True)

    def safe(fn):
        def w(*a, **k):
            try:
                fn(*a, **k)
            except Exception as e:  # keep the main loop alive no matter what
                print("bt-nowplaying: %r" % (e,), file=sys.stderr)
        return w

    def apply_interfaces(path, ifaces):
        path = str(path)
        if DEVICE_IF in ifaces:
            tr.device_update(path, py(ifaces[DEVICE_IF]))
        if PLAYER_IF in ifaces:
            tr.player_update(path, py(ifaces[PLAYER_IF]))
        if TRANSPORT_IF in ifaces:
            tr.transport_update(path, py(ifaces[TRANSPORT_IF]))

    def load_all():
        tr.players.clear(); tr.transports.clear(); tr.devices.clear()
        om = dbus.Interface(bus.get_object(BLUEZ, "/"), OBJMGR_IF)
        for path, ifaces in om.GetManagedObjects().items():
            apply_interfaces(path, ifaces)
        tr.publish(force=True)

    @safe
    def on_added(path, ifaces):
        apply_interfaces(path, ifaces)
        tr.publish()

    @safe
    def on_removed(path, ifaces):
        path = str(path)
        for i in ifaces:
            if i == PLAYER_IF:
                tr.player_remove(path)
            elif i == TRANSPORT_IF:
                tr.transport_remove(path)
            elif i == DEVICE_IF:
                tr.device_remove(path)
        tr.publish()

    @safe
    def on_props(iface, changed, invalidated, path=None):
        iface = str(iface)
        changed = py(changed)
        if iface == PLAYER_IF:
            tr.player_update(str(path), changed)
        elif iface == TRANSPORT_IF:
            tr.transport_update(str(path), changed)
        elif iface == DEVICE_IF:
            tr.device_update(str(path), changed)
            if changed.get("Connected") is False:
                # keep the device record but drop its players/transports
                for k in [k for k, v in tr.players.items() if v.get("device") == str(path)]:
                    del tr.players[k]
                for k in [k for k, v in tr.transports.items() if v.get("device") == str(path)]:
                    del tr.transports[k]
        else:
            return
        tr.publish()

    @safe
    def on_owner(owner):
        if owner:
            load_all()
        else:
            tr.players.clear(); tr.transports.clear(); tr.devices.clear()
            tr.publish()

    bus.add_signal_receiver(on_added, "InterfacesAdded", OBJMGR_IF, BLUEZ, None)
    bus.add_signal_receiver(on_removed, "InterfacesRemoved", OBJMGR_IF, BLUEZ, None)
    bus.add_signal_receiver(on_props, "PropertiesChanged", PROPS_IF, BLUEZ, None,
                            path_keyword="path")
    bus.watch_name_owner(BLUEZ, on_owner)  # fires now and on bluetoothd restarts

    loop = GLib.MainLoop()
    for s in (signal.SIGTERM, signal.SIGINT):
        GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, s, loop.quit)
    loop.run()
    tr.players.clear(); tr.transports.clear()
    tr.publish(force=True)


if __name__ == "__main__":
    main()
