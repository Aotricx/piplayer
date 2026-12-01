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
| [BlueZ](https://www.bluez.org/), [PipeWire](https://pipewire.org/), [WirePlumber](https://pipewire.pages.freedesktop.org/wireplumber/) | Bluetooth and audio | GPL-2.0+ / MIT / MIT |
| [SDL2](https://www.libsdl.org/), SDL2_ttf, SDL2_image | Display, fonts and images for the orb | zlib |
| [Inter](https://rsms.me/inter/) | Orb typography | SIL OFL 1.1 |

The full npm dependency tree is pinned in [`cast/package-lock.json`](cast/package-lock.json).
