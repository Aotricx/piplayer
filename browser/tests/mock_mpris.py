#!/usr/bin/python3
"""Stand-in for Chromium's MPRIS service, run as its own process (like the real thing).
Commands on stdin, one per line:  status <Playing|Paused|Stopped> | title <t> | artist <a> | art <url> | quit"""
import sys

import dbus
import dbus.service
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib

DBusGMainLoop(set_as_default=True)
bus = dbus.SessionBus()
name = dbus.service.BusName("org.mpris.MediaPlayer2.chromium.instance%d" % __import__("os").getpid(), bus)


class Player(dbus.service.Object):
    st = {"status": "Paused", "title": "Hello", "artist": "World", "art": ""}

    @dbus.service.method("org.freedesktop.DBus.Properties", in_signature="s", out_signature="a{sv}")
    def GetAll(self, iface):
        m = {"xesam:title": self.st["title"], "xesam:artist": dbus.Array([self.st["artist"]], signature="s"),
             "xesam:album": "Alb"}
        if self.st["art"]:
            m["mpris:artUrl"] = self.st["art"]
        return {"PlaybackStatus": self.st["status"], "Metadata": dbus.Dictionary(m, signature="sv")}

    @dbus.service.signal("org.freedesktop.DBus.Properties", signature="sa{sv}as")
    def PropertiesChanged(self, iface, changed, inval):
        pass


p = Player(bus, "/org/mpris/MediaPlayer2", bus_name=name)
loop = GLib.MainLoop()


def on_stdin(fd, cond):
    line = sys.stdin.readline()
    if not line or line.strip() == "quit":
        loop.quit()
        return False
    k, _, v = line.strip().partition(" ")
    if k in p.st:
        p.st[k] = v
        p.PropertiesChanged("org.mpris.MediaPlayer2.Player", {"PlaybackStatus": p.st["status"]}, [])
    return True


GLib.io_add_watch(sys.stdin.fileno(), GLib.IO_IN | GLib.IO_HUP, on_stdin)
print("ready", flush=True)
loop.run()
