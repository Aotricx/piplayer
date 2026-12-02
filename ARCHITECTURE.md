# Architecture

PiPlayer turns a Raspberry Pi 5 into an **appliance**. There is no desktop, X server or VNC, and by
default no browser or compositor either: power it on and it shows the orb. A real browser exists only
as an opt-in [browser mode](#browser-mode) that never replaces the direct orb. Each moving part is a
small, independent systemd unit that restarts itself, so one failure can't take the others down.

```mermaid
flowchart LR
  subgraph Phone / laptop
    YTM[YouTube Music app]
    SPA[Spotify app]
    DLNA[UPnP / DLNA app]
    AP[Any app → AirPlay]
    BT[Any app → Bluetooth]
  end
  KB[USB keyboard + mouse]
  subgraph Pi["Raspberry Pi 5 · Raspberry Pi OS Lite (Trixie)"]
    CAST["piplayer-cast<br/>yt-cast-receiver → mpv ← yt-dlp"]
    SPOT[piplayer-spotify<br/>go-librespot]
    UPNP[piplayer-upnp<br/>gmediarender]
    SHAIR[piplayer-shairport<br/>shairport-sync]
    BLUEZ[BlueZ A2DP sink<br/>+ auto-pair agent]
    INPUT[piplayer-input<br/>evdev key listener]
    BROWSER["piplayer-browser<br/>labwc + Chromium (on demand)"]
    EXCL[piplayer-exclusive<br/>one source at a time]
    PW[(PipeWire / WirePlumber)]
    NP[/"$XDG_RUNTIME_DIR/piplayer/<br/>nowplaying-*.json · up-*.json"/]
    ORB["piplayer-orb<br/>C · SDL2 KMSDRM · GLES2"]
  end
  YTM -- lounge / DIAL cast --> CAST
  SPA -- Spotify Connect --> SPOT
  DLNA -- UPnP AVTransport --> UPNP
  AP --> SHAIR
  BT --> BLUEZ
  KB --> INPUT
  INPUT -. starts .-> BROWSER
  CAST --> PW
  SPOT --> PW
  UPNP --> PW
  SHAIR --> PW
  BLUEZ --> PW
  BROWSER --> PW
  PW --> SPK[USB speaker / HDMI]
  PW -- monitor (parec) --> ORB
  CAST -.-> NP
  SPOT -.-> NP
  UPNP -.-> NP
  SHAIR -.-> NP
  BLUEZ -.-> NP
  BROWSER -.-> NP
  INPUT -.->|input.json| NP
  NP -.-> ORB
  NP -.-> EXCL
  EXCL -. pause .-> CAST
  EXCL -. pause .-> SPOT
  EXCL -. pause .-> UPNP
  ORB --> HDMI[Display via DRM/KMS]
  BROWSER -- "orb as overlay (F9)" --> HDMI
```

## Components
| Dir | Runs as | What it does |
|---|---|---|
| [`orb/`](orb) | system unit `piplayer-orb` (`User=player`) | Native fullscreen renderer. It draws a domain-warped fbm nebula in a GLES2 fragment shader, with 1,500 stars and shooting stars. The nebula renders into an FBO at an adaptive scale (0.35–1.0) to hold 60 fps, then upscales. Audio comes from `parec` on the default sink monitor, run through its own FFT into bass/mid/high bands with auto-gain. It shows now-playing text and art, and the [idle connect panel](#idle-connect-panel) when nothing is playing. `--overlay` runs it as a Wayland client on top of the browser. It uses the display's EDID-preferred mode and never forces one. |
| [`cast/`](cast) | user unit `piplayer-cast` | YouTube and YouTube Music cast receiver built on [`yt-cast-receiver`](https://github.com/patrickkfkan/yt-cast-receiver), playing through an mpv JSON-IPC player. Streams are resolved with yt-dlp; the next track is pre-resolved, mpv is respawned if it dies, and a bad video is skipped. A daily timer updates yt-dlp. Pairing state persists, and the "Link with TV code" codes are published for the orb. |
| [`audio/`](audio) | user + system units | PipeWire/WirePlumber with USB first and HDMI fallback, no suspend-on-idle and an 80% initial volume. AirPlay via shairport-sync, plus a BlueZ A2DP speaker with a Just-Works agent that only allows audio. It also runs the now-playing writers for AirPlay metadata and Bluetooth AVRCP, and turns off Wi-Fi power save. |
| [`connect/`](connect) | user units `piplayer-spotify`, `-upnp`, `-spotify-meta`, `-upnp-meta`, `-exclusive` | Spotify Connect via [go-librespot](https://github.com/devgianlu/go-librespot) (pinned release, sha256-checked) and a UPnP/DLNA audio renderer ([gmediarender](https://github.com/hzeller/gmrender-resurrect)), each with a now-playing writer. `piplayer-exclusive` pauses the other sources when one starts. Credentials and the UPnP UUID persist under `~/.local/state/piplayer/`. |
| [`browser/`](browser) | system units `piplayer-browser` (on demand) and `piplayer-input` (`User=player`) | [Browser mode](#browser-mode): labwc + Chromium with the orb as an overlay, the evdev key listener that starts it, an MPRIS → now-playing bridge, a Chromium managed policy, the Orb button extension with its native messaging host, and `seatd`. |
| [`build/`](build) | your computer (Docker) | Downloads and verifies Raspberry Pi OS Lite, then grows and bakes it in an **arm64 chroot**. It does the base setup (user, SSH key, Wi-Fi, hostname, watchdog, volatile journal, no first-boot wizard) and then runs each component's `install.sh`. The result is a ready-to-flash image: first boot needs no network installs. |

## Runtime contract
- **User `player`** has uid 1000 and groups `audio video render input bluetooth`. Linger is enabled,
  so the user manager and PipeWire run from boot with nobody logged in.
  `XDG_RUNTIME_DIR=/run/user/1000`.
- **Code** lives in `/opt/piplayer/<component>/`. **Config** is `/etc/piplayer/piplayer.env`
  (`PIPLAYER_NAME=…`: the cast/Spotify/AirPlay/UPnP/Bluetooth name), loaded with `EnvironmentFile=-`.
- Anything that makes or captures audio is a **user** unit in `/etc/systemd/user/`, enabled with
  `systemctl --global enable`. Everything else is a **system** unit, including browser mode, whose
  Chromium plays through the player's PipeWire session.
- Every daemon has `Restart=always` and `StartLimitIntervalSec=0`; the on-demand browser session is
  not restarted but falls back to the orb. The systemd hardware watchdog (`RuntimeWatchdogSec=15`)
  reboots a hung Pi.

### Now-playing files (sources → orb)
Each source writes its own file atomically (a temp file in the same directory, then rename):
`/run/user/1000/piplayer/nowplaying-<cast|airplay|bluetooth|spotify|upnp|browser>.json`

```json
{"source":"cast","state":"playing","title":"…","artist":"…","album":"…",
 "art":"/run/user/1000/piplayer/art-cast.jpg","updated":1764628800.5}
```
`state` is `playing`, `paused` or `stopped`. The orb shows the newest `playing` file, otherwise
the newest `paused` one (dimmed), otherwise just the orb with the idle connect panel. Writers set
`stopped` (or delete the file) when their source ends.

| Source | Written by | From |
|---|---|---|
| `cast` | `piplayer-cast` | the cast session and mpv |
| `airplay` | `piplayer-airplay-meta` | shairport-sync's metadata pipe |
| `bluetooth` | `piplayer-bt-nowplaying` | BlueZ AVRCP |
| `spotify` | `piplayer-spotify-meta` | go-librespot's local websocket API |
| `upnp` | `piplayer-upnp-meta` | polling the renderer's AVTransport service |
| `browser` | the MPRIS bridge, while browser mode runs | Chromium's media session; the file exists only while a titled track is playing or paused |

`piplayer-exclusive` watches the same files: when a source changes to `playing`, it pauses the other
pausable ones that are playing (`spotify`, `upnp`, `cast`). AirPlay and Bluetooth can't be paused
from the Pi, and the browser tab is left to the person using it. `PIPLAYER_EXCLUSIVE=0` turns it off.

### Idle connect panel
When nothing is playing the orb shows the device name, `<hostname>.local` and IP address, and one
column for every way to connect that exists:

| Entry | Shown when |
|---|---|
| YouTube Music | the `cast` component is installed (with the code from `cast-pairing-code.txt`) |
| AirPlay, Bluetooth | their units are installed |
| Spotify, UPnP / DLNA | the live marker `up-spotify.json` / `up-upnp.json` is present. The writers keep it (`{"source","name","updated"}`) **only while that receiver is reachable**. |
| Browser | browser mode is installed **and** a keyboard is attached (`input.json`, written by `piplayer-input`: `{"keyboard":bool,"pointer":bool,"updated"}`) |

All of these files live next to the now-playing files. An optional `sources.json`
(`{"spotify":false,…}`) there overrides any entry; the browser still needs a keyboard.

## Browser mode
The default boot is the direct KMSDRM orb. Browser mode is a second, on-demand display session,
`piplayer-browser.service` (system unit, `User=player`): **labwc** (the wlroots compositor Raspberry
Pi OS ships) running **Chromium** (native Wayland, profile in `~player/.config/piplayer-chromium`),
with the orb as a second Wayland client (`piplayer-orb --overlay`) started and stopped by
`piplayer-orb-overlay`.

- **Display hand-over.** The orb and browser units `Conflicts=` each other, since only one can own
  DRM master, and the orb waits (bounded) until the browser unit has let go. The browser unit is
  `Type=notify` (ready only once the compositor answers), feeds a watchdog only while it still does,
  and has `OnSuccess=`/`OnFailure=piplayer-orb.service`: a failed start, crash, hang, closed browser
  or three Chromium crashes in a row all end with the orb back on screen. On the way out
  `ExecStop=piplayer-browser-stop` closes Chromium's window first, so cookies (a fresh sign-in) are
  flushed to disk. The browser unit is never enabled at boot. GPU and input access come from `seatd`;
  there is no logind session, so everything stays in the unit's cgroup.
- **Switching.** `piplayer-input` (always on, python3-evdev) starts browser mode on a key press or
  mouse click while `/run/piplayer-browser` (the browser unit's `RuntimeDirectory=`) doesn't exist.
  In browser mode it only reacts to Ctrl+Alt+Backspace, in case the compositor is unresponsive.
  Inside the session labwc handles F9, Ctrl+F9, Ctrl+Alt+Backspace and Alt+F4, and `swayidle` shows
  the overlay after `PIPLAYER_BROWSER_IDLE_MIN` minutes.
- **Orb button.** A small Manifest V3 extension (`browser/extension/`, fixed ID
  `kckafbaeffkpobofheokajphiaplkfof` from the manifest `key`) is loaded with
  `--load-extension=/opt/piplayer/browser/extension`, which Debian's unbranded Chromium still honours,
  and pinned to the toolbar by the managed policy. It adds a floating **Orb** button (bottom-right,
  above YouTube Music's player bar, hidden in fullscreen) and a toolbar action; both send
  `{"cmd":"show"}` to the native messaging host `com.piplayer.orb`
  (`/etc/chromium/native-messaging-hosts/com.piplayer.orb.json` ->
  `/opt/piplayer/browser/bin/piplayer-orb-host`, caller origin checked), which runs
  `piplayer-orb-overlay show` (never a toggle) with `PIPLAYER_OVERLAY_GRACE=1.5`: the seconds the
  overlay ignores input (default 0.8), so the hand that just clicked can move away.
- **Audio.** Chromium plays through the player's PipeWire session like every other source, so the
  overlay reacts to it too.
- **Settings** (`piplayer.env`, all optional): `PIPLAYER_BROWSER_URL`, `PIPLAYER_BROWSER_IDLE_MIN`,
  `PIPLAYER_BROWSER_MODE`, `PIPLAYER_BROWSER_FLAGS`, `PIPLAYER_BROWSER_ENV` (`KEY=VAL …` for labwc).

More for maintainers in [`browser/README.md`](browser/README.md).

### Component installers
`build/` runs each selected `<component>/install.sh` (all of them unless `COMPONENTS` says otherwise;
`audio` and `orb` are required) as root **inside the arm64 chroot**, after base setup has created the
user and `piplayer.env`. Installers must be idempotent, install their own apt
dependencies, and install and enable their units. They must not start anything, because there is
no systemd, D-Bus or audio hardware in the chroot. That is also why every component can be
tested in a plain arm64 `debian:trixie` container (see [CI](.github/workflows/ci.yml)); there the
browser installer first adds the Raspberry Pi package archive that Pi OS already ships.

## Design notes
- **Why casting first, and the browser only on demand?** A browser kiosk means a compositor, GPU
  drivers, a Google sign-in on the device and 1+ GB of RAM. Casting keeps the phone as the UI and
  leaves the Pi to play audio and draw the orb. Browser mode is there for when a keyboard and mouse
  are plugged in, and it costs nothing until someone starts it.
- **Why a second display session instead of always running a compositor?** The direct orb is the
  most robust path. Keeping it as the default, and the fallback for anything that goes wrong in
  browser mode, means a browser problem never leaves a black screen.
- **Why AirPlay and Bluetooth too?** They don't depend on YouTube's internals. If the
  extractor breaks before yt-dlp ships a fix, you can still play YouTube Music on your phone and
  send the audio to the Pi.
- **Why DRM/KMS directly?** With no display server between the orb and the screen, there is
  nothing to crash or tear, and nothing to configure.
- **Why bake the image?** The alternative is a first-boot install over Wi-Fi, which takes
  15–30 minutes and is fragile. The baked image boots straight into the orb.
