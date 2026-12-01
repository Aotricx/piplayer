#!/usr/bin/python3
"""PiPlayer Bluetooth speaker setup + auto-accept pairing agent (python3-dbus).

* Registers a NoInputNoOutput default agent ("Just Works"): confirms pairing,
  trusts every device that pairs, authorises only audio services (A2DP/AVRCP).
* Keeps every adapter powered, pairable, discoverable forever, with
  Alias = PIPLAYER_NAME. Re-applies on bluetoothd restart/adapter hot-plug and
  every 30 s (self-heals if something flipped a property).
"""
import os
import signal
import sys

import dbus
import dbus.mainloop.glib
import dbus.service
from gi.repository import GLib

BLUEZ = "org.bluez"
AGENT_PATH = "/org/piplayer/agent"
AGENT_IF = "org.bluez.Agent1"
MGR_IF = "org.bluez.AgentManager1"
ADAPTER_IF = "org.bluez.Adapter1"
DEVICE_IF = "org.bluez.Device1"
OBJMGR_IF = "org.freedesktop.DBus.ObjectManager"
PROPS_IF = "org.freedesktop.DBus.Properties"

# short UUIDs: AudioSource 110a, AudioSink 110b, A/V RemoteControlTarget 110c,
# A2DP 110d, AVRCP 110e, A/V RemoteControl 110f
AUDIO_UUIDS = {"%04x" % n for n in (0x110A, 0x110B, 0x110C, 0x110D, 0x110E, 0x110F)}


def uuid_allowed(uuid):
    u = str(uuid).lower()
    return len(u) >= 8 and u[:4] == "0000" and u[4:8] in AUDIO_UUIDS and \
        u.endswith("-0000-1000-8000-00805f9b34fb")


def log(*a):
    print("bt-agent:", *a, file=sys.stderr, flush=True)


class Rejected(dbus.DBusException):
    _dbus_error_name = "org.bluez.Error.Rejected"


class Agent(dbus.service.Object):
    def __init__(self, bus, trust):
        super().__init__(bus, AGENT_PATH)
        self.trust = trust

    @dbus.service.method(AGENT_IF, in_signature="", out_signature="")
    def Release(self):
        log("agent released")

    @dbus.service.method(AGENT_IF, in_signature="o", out_signature="s")
    def RequestPinCode(self, device):
        log("pin request (legacy)", device)
        self.trust(device)
        return "0000"

    @dbus.service.method(AGENT_IF, in_signature="ouq", out_signature="")
    def DisplayPasskey(self, device, passkey, entered):
        pass

    @dbus.service.method(AGENT_IF, in_signature="os", out_signature="")
    def DisplayPinCode(self, device, pincode):
        pass

    @dbus.service.method(AGENT_IF, in_signature="o", out_signature="u")
    def RequestPasskey(self, device):
        log("passkey request", device)
        self.trust(device)
        return dbus.UInt32(0)

    @dbus.service.method(AGENT_IF, in_signature="ou", out_signature="")
    def RequestConfirmation(self, device, passkey):
        log("confirm", device)
        self.trust(device)

    @dbus.service.method(AGENT_IF, in_signature="o", out_signature="")
    def RequestAuthorization(self, device):
        log("authorize pairing", device)
        self.trust(device)

    @dbus.service.method(AGENT_IF, in_signature="os", out_signature="")
    def AuthorizeService(self, device, uuid):
        if uuid_allowed(uuid):
            log("authorize service", uuid, device)
            self.trust(device)
            return
        log("REJECT service", uuid, device)
        raise Rejected("service not allowed")

    @dbus.service.method(AGENT_IF, in_signature="", out_signature="")
    def Cancel(self):
        pass


class Manager:
    def __init__(self, bus, name):
        self.bus = bus
        self.name = name
        self.agent = Agent(bus, self.trust_device)
        self.registered = False

    def trust_device(self, path):
        """Deferred so we never make a blocking bluez call from inside an agent callback."""
        GLib.idle_add(self._trust_now, str(path))

    def _trust_now(self, path):
        try:
            props = dbus.Interface(self.bus.get_object(BLUEZ, path), PROPS_IF)
            if not bool(props.Get(DEVICE_IF, "Trusted")):
                props.Set(DEVICE_IF, "Trusted", dbus.Boolean(True))
                log("trusted", path)
        except dbus.DBusException as e:
            log("trust failed", path, e)
        return False

    def register(self):
        mgr = dbus.Interface(self.bus.get_object(BLUEZ, "/org/bluez"), MGR_IF)
        try:
            mgr.RegisterAgent(AGENT_PATH, "NoInputNoOutput")
        except dbus.DBusException as e:
            if "AlreadyExists" not in str(e):
                raise
        mgr.RequestDefaultAgent(AGENT_PATH)
        self.registered = True
        log("agent registered")

    def managed(self):
        om = dbus.Interface(self.bus.get_object(BLUEZ, "/"), OBJMGR_IF)
        return om.GetManagedObjects()

    def configure_adapter(self, path):
        props = dbus.Interface(self.bus.get_object(BLUEZ, path), PROPS_IF)
        want = [
            ("Alias", dbus.String(self.name)),
            ("PairableTimeout", dbus.UInt32(0)),
            ("DiscoverableTimeout", dbus.UInt32(0)),
            ("Powered", dbus.Boolean(True)),
            ("Pairable", dbus.Boolean(True)),
            ("Discoverable", dbus.Boolean(True)),
        ]
        for k, v in want:
            try:
                if props.Get(ADAPTER_IF, k) != v:
                    props.Set(ADAPTER_IF, k, v)
                    log("adapter", path, "set", k, "=", v)
            except dbus.DBusException as e:
                log("adapter set failed", k, e)

    def reconcile(self):
        """Idempotent: register agent, configure adapters, trust paired devices."""
        try:
            if not self.registered:
                self.register()
            for path, ifaces in self.managed().items():
                if ADAPTER_IF in ifaces:
                    self.configure_adapter(path)
                if DEVICE_IF in ifaces:
                    d = ifaces[DEVICE_IF]
                    if bool(d.get("Paired", False)) and not bool(d.get("Trusted", False)):
                        self.trust_device(path)
        except dbus.DBusException as e:
            log("reconcile failed:", e)
            self.registered = False
        return True  # keep the GLib timer


def main():
    dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
    bus = dbus.SystemBus()
    name = os.environ.get("PIPLAYER_NAME", "").strip() or "PiPlayer"
    mgr = Manager(bus, name)

    def on_owner(owner):
        mgr.registered = False
        if owner:
            GLib.idle_add(lambda: (mgr.reconcile(), False)[1])

    def on_added(path, ifaces):
        if ADAPTER_IF in ifaces or DEVICE_IF in ifaces:
            GLib.idle_add(lambda: (mgr.reconcile(), False)[1])

    def on_props(iface, changed, invalidated, path=None):
        if str(iface) == DEVICE_IF and bool(changed.get("Paired", False)):
            mgr.trust_device(str(path))  # trust on pair
        elif str(iface) == ADAPTER_IF and any(
                k in changed for k in ("Powered", "Discoverable", "Pairable")):
            GLib.idle_add(lambda: (mgr.reconcile(), False)[1])

    bus.add_signal_receiver(on_added, "InterfacesAdded", OBJMGR_IF, BLUEZ, None)
    bus.add_signal_receiver(on_props, "PropertiesChanged", PROPS_IF, BLUEZ, None,
                            path_keyword="path")
    bus.watch_name_owner(BLUEZ, on_owner)
    GLib.timeout_add_seconds(30, mgr.reconcile)

    loop = GLib.MainLoop()
    for s in (signal.SIGTERM, signal.SIGINT):
        GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, s, loop.quit)
    loop.run()


if __name__ == "__main__":
    main()
