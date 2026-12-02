<div align="center">

# PiPlayer

**A Raspberry Pi 5 that turns any screen into a living, audio-reactive nebula and plays your music.**<br>
Cast from YouTube Music or Spotify, or use AirPlay, Bluetooth or UPnP. Boots straight into the orb, nothing to babysit.

<img src="docs/media/orb.webp" alt="The PiPlayer orb: a swirling blue-violet nebula pulsing to music, with stars and shooting stars" width="960">

<sub>▶ <a href="docs/media/orb.mp4">Watch in full quality (1920×1200 MP4)</a></sub>

[![CI](../../actions/workflows/ci.yml/badge.svg)](../../actions/workflows/ci.yml)
![Raspberry Pi 5](https://img.shields.io/badge/Raspberry%20Pi-5-c51a4a?logo=raspberrypi&logoColor=white)
![Raspberry Pi OS Trixie](https://img.shields.io/badge/Pi%20OS-Lite%20Trixie%2064--bit-2f2f6f)
![License: MIT](https://img.shields.io/badge/license-MIT-6b5bd6)

</div>

---

## What it is

Plug a Raspberry Pi 5 into a display and a USB speaker and power it on. Seconds later the screen
fills with a slowly swirling nebula. Hit **Cast** in the YouTube Music app on your phone, pick
**PiPlayer**, and the music plays from the Pi while the orb breathes with it: the bass swells the
core and the highs stir the gas. Song, artist and album art fade in at the bottom of the screen.
Spotify, AirPlay, Bluetooth and UPnP/DLNA work too, and with a USB keyboard and mouse plugged in
the Pi can switch to a real browser on its own screen.

<p align="center"><img src="docs/media/display.png" alt="PiPlayer running on a monitor, showing the orb and the current track" width="760"></p>

<table>
<tr>
<td width="50%"><img src="docs/media/now-playing.png" alt="Orb with now-playing title, artist and album art"><br><sub><b>Now playing:</b> title, artist and art fade in on each track change, then settle down.</sub></td>
<td width="50%"><img src="docs/media/idle.png" alt="Idle orb with the device name and address on top and a column for each way to connect: YouTube Music with its TV code, Spotify, AirPlay, Bluetooth, UPnP / DLNA and Browser"><br><sub><b>Idle:</b> the device name and address, plus every way to connect that is available, including the TV code for linking the YouTube Music app.</sub></td>
</tr>
</table>

## Features

- 🌌 **The orb.** A native C + OpenGL ES 2 renderer drawing straight to the display through
  DRM/KMS, with no X or Wayland in the way (browser mode runs it as a Wayland overlay). It has a domain-warped nebula, 1,500 tinted, twinkling stars
  (some with soft halos) and glowing shooting stars, and adapts its internal resolution to hold 60 fps on the Pi 5's GPU.
- 🎵 **Audio-reactive.** It reads PipeWire's output monitor, runs an FFT and splits it into
  bass, mid and high envelopes with auto-gain, so quiet acoustic tracks and loud electronic ones
  both look good.
- 📱 **YouTube Music casting.** The Pi appears in the YouTube Music (and YouTube) app's Cast menu
  and streams the audio itself. Lock your phone or walk away and it keeps playing. TV-code linking
  is supported when discovery doesn't work.
- 🟢 **Spotify Connect** (Spotify **Premium** required). Pick PiPlayer in the Spotify app's device
  list and the Pi streams from Spotify itself at up to 320 kbps.
- 📻 **UPnP / DLNA renderer** for BubbleUPnP, Plex, mconnect, foobar2000, VLC, Windows
  *Cast to device* and friends (audio only).
- 🍏 **AirPlay** and 🔵 **Bluetooth speaker** modes, with now-playing metadata from both, so
  *any* app works too.
- 🌐 **[Browser mode](#browser-mode).** Press any key on a USB keyboard and Chromium opens on the
  Pi's screen at music.youtube.com. **F9** flips between the browser and the orb while the music
  keeps playing, and if the browser ever crashes or hangs the orb comes back by itself.
- 🔌 **Idle connection screen.** When nothing is playing, the orb lists every way to connect that is
  available right now, each with an icon, under the device name, host name and IP address.
- ☝️ **One source at a time.** When Spotify, UPnP or YouTube casting starts, the other ones are
  paused so they don't play over each other.
- 🔊 **Plug-and-play audio.** A USB speaker is preferred and HDMI is the fallback, with
  hot-plug, no pops and no idle suspend.
- 🛡️ **Self-healing.** Every service restarts itself, a hardware watchdog reboots a hung Pi,
  the journal is kept in RAM to protect the SD card, and yt-dlp updates itself daily.
- 📦 **Baked image.** You build one ready-to-flash image with your Wi-Fi and SSH key. First boot
  goes straight to the orb, with no setup wizard and no 30-minute install.

## What you need

| | |
|---|---|
| **Raspberry Pi 5** | Any RAM size |
| **microSD card** | 8 GB or larger |
| **Display** | Any HDMI or DVI monitor or TV, on micro-HDMI port 0 (next to USB-C power). It runs at the monitor's own preferred resolution. |
| **Speaker** | USB speaker or USB DAC (recommended), or HDMI audio. The Pi 5 has no headphone jack. |
| **Keyboard + mouse** | Optional, USB. Only needed for browser mode. |
| **Power** | Official 27 W USB-C supply recommended |
| **To build** | macOS or Linux with Docker. Apple Silicon and arm64 Linux build natively; x86_64 uses QEMU via binfmt. |

## Quick start

```sh
git clone <this repo> piplayer && cd piplayer
ssh-keygen -t ed25519                 # if you don't have an SSH key yet
cp config.example.env config.env      # set your Wi-Fi, name, timezone
./piplayer build                      # ~2–5 min: download Pi OS, bake image → out/piplayer.img
./piplayer verify                     # optional: 90+ offline checks of the image
./piplayer flash                      # or Raspberry Pi Imager → "Use custom" → out/piplayer.img
```

Put the card in the Pi, connect the display, speaker and power, and wait about a minute for
first boot (it expands the filesystem). Then:

| To play from… | Do this |
|---|---|
| **YouTube Music app** | Tap **Cast** → **PiPlayer** |
| …if PiPlayer isn't listed | YouTube Music → Settings → *Link with TV code* → enter the code shown on the orb |
| **Spotify app** (Premium) | Tap the *Connect to a device* icon → **PiPlayer**. The first account that connects is remembered. |
| **iPhone / iPad / Mac** | Choose **PiPlayer** as the AirPlay speaker |
| **UPnP / DLNA apps** | Select the **PiPlayer** renderer and play audio to it |
| **Anything else** | Pair with **PiPlayer** over Bluetooth (no PIN) |
| **A keyboard on the Pi** | Press any key while the orb is showing to open [browser mode](#browser-mode) |

> **Note:** TV codes only work from the phone apps; YouTube doesn't support them on computers.
> Casting, Spotify and UPnP discovery need the phone and the Pi on the same network, and some
> office or guest Wi-Fi networks block devices from seeing each other.

## Browser mode

A real Chromium on the Pi's own screen, used with a USB keyboard and mouse and opened on
**music.youtube.com**. Sign in to Google once; the sign-in is kept on the Pi across reboots.

| Do this | What happens |
|---|---|
| Press **any key** (or click) while the orb is showing | Browser mode starts (a few seconds). The idle screen offers it whenever a keyboard is plugged in. |
| Click the **Orb** button (a small pill at the bottom-right of the page) or the orb icon in the toolbar | Same as F9, with the mouse: the orb appears over the browser and the music keeps playing. |
| **F9** in the browser | The orb appears over the browser and the music keeps playing. Press **any key, click or move the mouse** to go back (**F9** again also works). After an Orb click it ignores input for about a second and a half, so your hand can move away. |
| Leave the Pi alone for 5 minutes in the browser | The orb appears on its own as a screensaver. Any input returns to the browser. |
| **Ctrl+F9**, **Ctrl+Alt+Backspace**, or close the window (**Alt+F4** or the ✕) | Leave browser mode, back to the plain orb. |

Browser mode is a second display session: the Pi still boots into the plain orb, and if the browser
crashes or hangs it falls back to the orb by itself. Casting, AirPlay and Bluetooth keep working in
browser mode, and the orb overlay shows what is playing. The browser tab is yours to control, so it
isn't covered by [one source at a time](#spotify-upnp-and-one-source-at-a-time): pause a cast before
playing something in the browser. `./piplayer browser` and `./piplayer orb` switch modes over SSH.

Optional settings in `/etc/piplayer/piplayer.env` on the Pi:

| Key | Default | Meaning |
|---|---|---|
| `PIPLAYER_BROWSER_URL` | `https://music.youtube.com` | Start page |
| `PIPLAYER_BROWSER_IDLE_MIN` | `5` | Minutes of no input before the orb screensaver; `0` = never |
| `PIPLAYER_BROWSER_MODE` | `window` | `window`, `fullscreen`, or `kiosk` (no address bar) |
| `PIPLAYER_BROWSER_FLAGS` | — | Extra Chromium flags, e.g. `--disable-gpu` |

No ad blocker is installed, so the free YouTube Music tier plays ads as it does anywhere.

## Spotify, UPnP and one source at a time

Spotify Connect ([go-librespot](https://github.com/devgianlu/go-librespot)) and the UPnP/DLNA
renderer ([gmrender-resurrect](https://github.com/hzeller/gmrender-resurrect)) are both found by
multicast (mDNS and SSDP). Each is listed on the idle screen only while it is actually running.

PipeWire would happily mix every source, so when one starts, PiPlayer pauses a playing Spotify,
UPnP or YouTube cast session (tap Play on the phone to resume a paused cast). AirPlay, Bluetooth
and the browser can't be paused this way and mix with whatever else is playing. Optional settings in
`/etc/piplayer/piplayer.env`:

| Key | Default | Meaning |
|---|---|---|
| `PIPLAYER_EXCLUSIVE` | `1` | `0` lets sources mix |
| `PIPLAYER_SPOTIFY_BITRATE` | `320` | `96`, `160` or `320` kbps |
| `PIPLAYER_SPOTIFY_INITIAL_VOLUME` | `70` | `0`–`100` |
| `PIPLAYER_UPNP_IFACE` | *(automatic)* | Pin the UPnP renderer to one network interface |

## Configuration

`config.env` (copied from [`config.example.env`](config.example.env), and never committed):

| Key | Default | Meaning |
|---|---|---|
| `WIFI_SSID` / `WIFI_PSK` | — | Wi-Fi network. Leave empty for Ethernet only. |
| `WIFI_COUNTRY` | `US` | Two-letter regulatory domain |
| `TIMEZONE` | `Etc/UTC` | e.g. `Europe/Berlin` |
| `HOSTNAME` | `piplayer` | Reachable as `<hostname>.local` |
| `DEVICE_NAME` | `PiPlayer` | Name shown in Cast, Spotify, AirPlay, UPnP and Bluetooth menus |
| `SSH_PUBKEY` | `~/.ssh/id_ed25519.pub` | Key-only SSH login for user `player` |
| `PLAYER_PASSWORD` | *(empty = locked)* | Optional local password |
| `EXTRA_CA_FILE` | — | Extra CA bundle trusted **only during the build**, for networks that inspect HTTPS |
| `COMPONENTS` | *(everything)* | `audio cast orb browser connect`. `audio` and `orb` are required; leave out `cast` (YouTube), `browser` (browser mode) or `connect` (Spotify + UPnP) for a smaller image. |

To rename the device after flashing, edit `/etc/piplayer/piplayer.env` on the Pi and reboot.

## Managing it

```sh
./piplayer status    # services + what's playing
./piplayer logs      # live logs
./piplayer restart   # restart the orb and the receivers (leaves a browser session alone)
./piplayer update    # update yt-dlp now (if YouTube playback suddenly breaks)
./piplayer code      # show the TV codes
./piplayer browser   # switch the screen to browser mode
./piplayer orb       # switch back to the plain orb
./piplayer deploy-browser   # install/update browser mode + the orb on a running Pi, no reflash
./piplayer ssh       # shell on the Pi
```

## How it works

```
 phone ──cast──▶ piplayer-cast (yt-cast-receiver → mpv ← yt-dlp) ─┐
 phone ─Spotify▶ piplayer-spotify (go-librespot) ──────────────────┤
 app ───UPnP───▶ piplayer-upnp (gmediarender) ─────────────────────┤
 phone ─AirPlay▶ shairport-sync ───────────────────────────────────┼─▶ PipeWire ─▶ USB speaker
 phone ───BT───▶ BlueZ A2DP sink ──────────────────────────────────┤      │
 keyboard ─────▶ piplayer-browser (labwc + Chromium, on demand) ───┘    monitor
                                                                          │
        now-playing JSON (one file per source) ──────▶ piplayer-orb ◀─────┘
                                                            │
                                      DRM/KMS (or Wayland overlay) ──▶ display
```

Every daemon is an independent systemd unit with `Restart=always`, and the browser session falls
back to the orb. See
**[ARCHITECTURE.md](ARCHITECTURE.md)** for the full design, the runtime contract and the
reasons behind each choice.

```
orb/     C + SDL2 + GLES2 renderer, systemd unit, snapshot/fuzz tests
cast/    YouTube / YouTube Music cast receiver (Node), mpv player, yt-dlp updater
audio/   PipeWire/WirePlumber config, AirPlay, Bluetooth sink + agent, metadata writers
connect/ Spotify Connect (go-librespot) + UPnP/DLNA renderer (gmediarender), metadata writers, one-source arbiter
browser/ browser mode: labwc + Chromium + orb overlay, key listener, now-playing bridge, e2e test
build/   image baker (Docker arm64 chroot), flash + verify helpers
docs/    media and render script
```

## Development

Each component has an idempotent `install.sh` that runs inside a plain `debian:trixie` arm64
container, which is how CI tests them:

```sh
docker run --rm -it -v "$PWD:/src" debian:trixie bash
# inside: create user 'player' (uid 1000) + /etc/piplayer/piplayer.env, then
cd /src/orb && bash install.sh
```

`bash build/tests/test_host.sh` tests the config handling and the `./piplayer` helper without Docker
or a Pi. The component unit tests are listed in [CI](.github/workflows/ci.yml); browser mode also has
an end-to-end test ([`browser/tests/e2e/ci.sh`](browser/tests/e2e/ci.sh)).

The orb renders headless for screenshots and recordings (`--snapshot`, `--record`) using Mesa's
software renderer. [`docs/media/render.sh`](docs/media/render.sh) regenerates every image in
this README.

## Status and caveats

- Built for and tested on a **Raspberry Pi 5** with Raspberry Pi OS Lite (Trixie). Other Pis may
  work, but they're untested.
- YouTube casting relies on unofficial protocols and yt-dlp. YouTube changes break this from time
  to time, and the daily yt-dlp update usually fixes it. Spotify, UPnP, AirPlay and Bluetooth
  don't depend on that extractor.
- Spotify Connect goes through go-librespot, an unofficial client, and needs a Premium account.
  It can break when Spotify changes things.
- Browser mode's automated tests run headless, so they can't cover the display hand-over between
  the orb and the compositor, GPU acceleration in Chromium, or real keyboards and mice.
- Not affiliated with or endorsed by Google, YouTube, Spotify, Apple or Raspberry Pi Ltd. Use it in
  line with the terms of the services you play from.

## License

[MIT](LICENSE). Third-party components installed at build time keep their own licenses; see
[THIRD_PARTY.md](THIRD_PARTY.md).
