# Architecture

PiPlayer turns a Raspberry Pi 5 into an **appliance**. There is no desktop, browser, X server,
Wayland compositor or VNC. Power it on and it shows the orb. Each moving part is a small,
independent systemd unit that restarts itself, so one failure can't take the others down.

```mermaid
flowchart LR
  subgraph Phone / laptop
    YTM[YouTube Music app]
    AP[Any app → AirPlay]
    BT[Any app → Bluetooth]
  end
  subgraph Pi["Raspberry Pi 5 · Raspberry Pi OS Lite (Trixie)"]
    CAST["piplayer-cast<br/>yt-cast-receiver → mpv ← yt-dlp"]
    SHAIR[piplayer-shairport<br/>shairport-sync]
    BLUEZ[BlueZ A2DP sink<br/>+ auto-pair agent]
    PW[(PipeWire / WirePlumber)]
    NP[/"$XDG_RUNTIME_DIR/piplayer/<br/>nowplaying-*.json"/]
    ORB["piplayer-orb<br/>C · SDL2 KMSDRM · GLES2"]
  end
  YTM -- lounge / DIAL cast --> CAST
  AP --> SHAIR
  BT --> BLUEZ
  CAST --> PW
  SHAIR --> PW
  BLUEZ --> PW
  PW --> SPK[USB speaker / HDMI]
  PW -- monitor (parec) --> ORB
  CAST -.-> NP
  SHAIR -.-> NP
  BLUEZ -.-> NP
  NP -.-> ORB
  ORB --> HDMI[Display via DRM/KMS]
```

## Components
| Dir | Runs as | What it does |
|---|---|---|
| [`orb/`](orb) | system unit `piplayer-orb` (`User=player`) | Native fullscreen renderer. It draws a domain-warped fbm nebula in a GLES2 fragment shader, with 1,500 stars and shooting stars. The nebula renders into an FBO at an adaptive scale (0.35–1.0) to hold 60 fps, then upscales. Audio comes from `parec` on the default sink monitor, run through its own FFT into bass/mid/high bands with auto-gain. It shows now-playing text and art, and a cast hint plus TV code when idle. It uses the display's EDID-preferred mode and never forces one. |
| [`cast/`](cast) | user unit `piplayer-cast` | YouTube and YouTube Music cast receiver built on [`yt-cast-receiver`](https://github.com/patrickkfkan/yt-cast-receiver), playing through an mpv JSON-IPC player. Streams are resolved with yt-dlp; the next track is pre-resolved, mpv is respawned if it dies, and a bad video is skipped. A daily timer updates yt-dlp. Pairing state persists, and the "Link with TV code" codes are published for the orb. |
| [`audio/`](audio) | user + system units | PipeWire/WirePlumber with USB first and HDMI fallback, no suspend-on-idle and an 80% initial volume. AirPlay via shairport-sync, plus a BlueZ A2DP speaker with a Just-Works agent that only allows audio. It also runs the now-playing writers for AirPlay metadata and Bluetooth AVRCP, and turns off Wi-Fi power save. |
| [`build/`](build) | your computer (Docker) | Downloads and verifies Raspberry Pi OS Lite, then grows and bakes it in an **arm64 chroot**. It does the base setup (user, SSH key, Wi-Fi, hostname, watchdog, volatile journal, no first-boot wizard) and then runs each component's `install.sh`. The result is a ready-to-flash image: first boot needs no network installs. |

## Runtime contract
- **User `player`** has uid 1000 and groups `audio video render input bluetooth`. Linger is enabled,
  so the user manager and PipeWire run from boot with nobody logged in.
  `XDG_RUNTIME_DIR=/run/user/1000`.
- **Code** lives in `/opt/piplayer/<component>/`. **Config** is `/etc/piplayer/piplayer.env`
  (`PIPLAYER_NAME=…`: the cast/AirPlay/Bluetooth name), loaded with `EnvironmentFile=-`.
- Anything that makes or captures audio is a **user** unit in `/etc/systemd/user/`, enabled with
  `systemctl --global enable`. Everything else is a **system** unit.
- Every unit has `Restart=always` and `StartLimitIntervalSec=0`. The systemd hardware watchdog
  (`RuntimeWatchdogSec=15`) reboots a hung Pi.

### Now-playing files (sources → orb)
Each source writes its own file atomically (a temp file in the same directory, then rename):
`/run/user/1000/piplayer/nowplaying-<cast|airplay|bluetooth>.json`

```json
{"source":"cast","state":"playing","title":"…","artist":"…","album":"…",
 "art":"/run/user/1000/piplayer/art-cast.jpg","updated":1764628800.5}
```
`state` is `playing`, `paused` or `stopped`. The orb shows the newest `playing` file, otherwise
the newest `paused` one (dimmed), otherwise just the orb with the idle hint. The cast receiver also
writes `cast-pairing-code.txt` for the idle hint.

### Component installers
`build/` runs each `<component>/install.sh` as root **inside the arm64 chroot**, after base setup
has created the user and `piplayer.env`. Installers must be idempotent, install their own apt
dependencies, and install and enable their units. They must not start anything, because there is
no systemd, D-Bus or audio hardware in the chroot. That is also why every component can be
tested in a plain `debian:trixie` container (see [CI](.github/workflows/ci.yml)).

## Design notes
- **Why casting instead of a browser on the Pi?** A browser kiosk means a compositor, GPU
  drivers, a Google sign-in on the device and 1+ GB of RAM. Casting keeps the phone as the UI and
  leaves the Pi to play audio and draw the orb.
- **Why AirPlay and Bluetooth too?** They don't depend on YouTube's internals. If the
  extractor breaks before yt-dlp ships a fix, you can still play YouTube Music on your phone and
  send the audio to the Pi.
- **Why DRM/KMS directly?** With no display server between the orb and the screen, there is
  nothing to crash or tear, and nothing to configure.
- **Why bake the image?** The alternative is a first-boot install over Wi-Fi, which takes
  15–30 minutes and is fragile. The baked image boots straight into the orb.
