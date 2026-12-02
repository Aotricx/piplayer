# Third-party software

This repository contains only PiPlayer's own source (MIT). The image builder downloads and
installs the following at build time. None of it is vendored here. If you redistribute a built
image, you are redistributing these components and their licenses apply.

| Component | Used for | License |
|---|---|---|
| [Raspberry Pi OS Lite](https://www.raspberrypi.com/software/) (Debian Trixie) | Base OS | Various (mostly GPL / LGPL / BSD / MIT) |
| [yt-cast-receiver](https://github.com/patrickkfkan/yt-cast-receiver) | YouTube / YouTube Music cast protocol (DIAL + lounge) | MIT |
| [peer-dial](https://www.npmjs.com/package/@patrickkfkan/peer-dial), [peer-ssdp](https://www.npmjs.com/package/@patrickkfkan/peer-ssdp) | DIAL / SSDP discovery (dependencies of yt-cast-receiver) | LGPL-3.0 |
| [YouTube.js](https://github.com/LuanRT/YouTube.js) | InnerTube client (dependency of yt-cast-receiver) | MIT |
| [yt-dlp](https://github.com/yt-dlp/yt-dlp) | Stream resolution | Unlicense |
| [mpv](https://mpv.io/) | Audio playback | GPL-2.0+ / LGPL-2.1+ |
| [shairport-sync](https://github.com/mikebrady/shairport-sync) | AirPlay receiver | MIT (with other bundled licenses) |
| [go-librespot](https://github.com/devgianlu/go-librespot) | Spotify Connect receiver (prebuilt arm64 release, pinned + sha256-checked) | GPL-3.0 |
| [gmrender-resurrect](https://github.com/hzeller/gmrender-resurrect) (`gmediarender`), [libupnp](https://github.com/pupnp/pupnp) | UPnP / DLNA audio renderer | GPL-2.0+; BSD-3-Clause |
| [GStreamer](https://gstreamer.freedesktop.org/) (base, good, ugly, libav, pulseaudio) | Decoding for the UPnP renderer | LGPL-2.0+ / LGPL-2.1+ (a few plugins GPL-2.0+); libav links FFmpeg |
| [websockets](https://github.com/python-websockets/websockets) (`python3-websockets`) | go-librespot events | BSD-3-Clause |
| [Avahi](https://avahi.org/) | mDNS (`.local`, Spotify discovery) | LGPL-2.1+ |
| [Chromium](https://www.chromium.org/) | Browser mode | BSD-3-Clause, plus many bundled third-party licenses |
| [labwc](https://github.com/labwc/labwc) | Wayland compositor for browser mode | GPL-2.0 |
| [wlroots](https://gitlab.freedesktop.org/wlroots/wlroots) | Compositor library used by labwc | MIT |
| [seatd / libseat](https://git.sr.ht/~kennylevinsen/seatd) | GPU and input access without a login session | MIT |
| [swayidle](https://github.com/swaywm/swayidle), [wayland-utils](https://gitlab.freedesktop.org/wayland/wayland-utils), [wlrctl](https://git.sr.ht/~brocellous/wlrctl), [wtype](https://github.com/atx/wtype) | Screensaver timer, compositor probe, clean browser shutdown | MIT |
| [python-evdev](https://github.com/gvalkov/python-evdev) (`python3-evdev`) | Keyboard / mouse listener | BSD-3-Clause |
| [D-Bus](https://www.freedesktop.org/wiki/Software/dbus/), [dbus-python](https://gitlab.freedesktop.org/dbus/dbus-python), [PyGObject](https://gitlab.gnome.org/GNOME/pygobject) | Browser now-playing (MPRIS) bridge | AFL-2.1 or GPL-2.0+; MIT; LGPL-2.1+ |
| [DMZ cursor theme](https://packages.debian.org/trixie/dmz-cursor-theme) | Mouse pointer in browser mode | CC-BY-SA-3.0 |
| [Liberation](https://github.com/liberationfonts/liberation-fonts), [Noto Color Emoji](https://github.com/googlefonts/noto-emoji) fonts | Web page text in browser mode | SIL OFL 1.1 |
| [BlueZ](https://www.bluez.org/), [PipeWire](https://pipewire.org/), [WirePlumber](https://pipewire.pages.freedesktop.org/wireplumber/) | Bluetooth and audio | GPL-2.0+ / MIT / MIT |
| [SDL2](https://www.libsdl.org/), SDL2_ttf, SDL2_image | Display, fonts and images for the orb | zlib |
| [Inter](https://rsms.me/inter/) | Orb typography | SIL OFL 1.1 |

Spotify, YouTube, AirPlay and the other service names are trademarks of their owners.

The full npm dependency tree is pinned in [`cast/package-lock.json`](cast/package-lock.json).
