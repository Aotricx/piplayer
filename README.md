<div align="center">

# PiPlayer

**A Raspberry Pi 5 that turns any screen into a living, audio-reactive nebula and plays your music.**<br>
Cast from YouTube Music, AirPlay or Bluetooth. No desktop, no browser, nothing to babysit.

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

<p align="center"><img src="docs/media/display.png" alt="PiPlayer running on a monitor, showing the orb and the current track" width="760"></p>

<table>
<tr>
<td width="50%"><img src="docs/media/now-playing.png" alt="Orb with now-playing title, artist and album art"><br><sub><b>Now playing:</b> title, artist and art fade in on each track change, then settle down.</sub></td>
<td width="50%"><img src="docs/media/idle.png" alt="Idle orb with a cast hint and TV code"><br><sub><b>Idle:</b> it shows how to connect, including a TV code for linking the YouTube Music app.</sub></td>
</tr>
</table>

## Features

- 🌌 **The orb.** A native C + OpenGL ES 2 renderer drawing straight to the display through
  DRM/KMS, with no X or Wayland. It has a domain-warped nebula, 1,500 tinted, twinkling stars
  (some with soft halos) and glowing shooting stars, and adapts its internal resolution to hold 60 fps on the Pi 5's GPU.
- 🎵 **Audio-reactive.** It reads PipeWire's output monitor, runs an FFT and splits it into
  bass, mid and high envelopes with auto-gain, so quiet acoustic tracks and loud electronic ones
  both look good.
- 📱 **YouTube Music casting.** The Pi appears in the YouTube Music (and YouTube) app's Cast menu
  and streams the audio itself. Lock your phone or walk away and it keeps playing. TV-code linking
  is supported when discovery doesn't work.
- 🍏 **AirPlay** and 🔵 **Bluetooth speaker** modes, with now-playing metadata from both, so
  *any* app works too.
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
| **Power** | Official 27 W USB-C supply recommended |
| **To build** | macOS or Linux with Docker. Apple Silicon and arm64 Linux build natively; x86_64 uses QEMU via binfmt. |

## Quick start

```sh
git clone <this repo> piplayer && cd piplayer
ssh-keygen -t ed25519                 # if you don't have an SSH key yet
cp config.example.env config.env      # set your Wi-Fi, name, timezone
./piplayer build                      # ~2–5 min: download Pi OS, bake image → out/piplayer.img
./piplayer verify                     # optional: 50+ offline checks of the image
./piplayer flash                      # or Raspberry Pi Imager → "Use custom" → out/piplayer.img
```

Put the card in the Pi, connect the display, speaker and power, and wait about a minute for
first boot (it expands the filesystem). Then:

| To play from… | Do this |
|---|---|
| **YouTube Music app** | Tap **Cast** → **PiPlayer** |
| …if PiPlayer isn't listed | YouTube Music → Settings → *Link with TV code* → enter the code shown on the orb |
| **iPhone / iPad / Mac** | Choose **PiPlayer** as the AirPlay speaker |
| **Anything else** | Pair with **PiPlayer** over Bluetooth (no PIN) |

> **Note:** TV codes only work from the phone apps; YouTube doesn't support them on computers.
> Casting discovery needs the phone and the Pi on the same network, and some office or guest
> Wi-Fi networks block devices from seeing each other.

## Configuration

`config.env` (copied from [`config.example.env`](config.example.env), and never committed):

| Key | Default | Meaning |
|---|---|---|
| `WIFI_SSID` / `WIFI_PSK` | — | Wi-Fi network. Leave empty for Ethernet only. |
| `WIFI_COUNTRY` | `US` | Two-letter regulatory domain |
| `TIMEZONE` | `Etc/UTC` | e.g. `Europe/Berlin` |
| `HOSTNAME` | `piplayer` | Reachable as `<hostname>.local` |
| `DEVICE_NAME` | `PiPlayer` | Name shown in Cast, AirPlay and Bluetooth menus |
| `SSH_PUBKEY` | `~/.ssh/id_ed25519.pub` | Key-only SSH login for user `player` |
| `PLAYER_PASSWORD` | *(empty = locked)* | Optional local password |
| `EXTRA_CA_FILE` | — | Extra CA bundle trusted **only during the build**, for networks that inspect HTTPS |

To rename the device after flashing, edit `/etc/piplayer/piplayer.env` on the Pi and reboot.

## Managing it

```sh
./piplayer status    # services + what's playing
./piplayer logs      # live logs
./piplayer restart   # restart orb, cast receiver, AirPlay
./piplayer update    # update yt-dlp now (if YouTube playback suddenly breaks)
./piplayer code      # show the TV codes
./piplayer ssh       # shell on the Pi
```

## How it works

```
 phone ──cast──▶ piplayer-cast (yt-cast-receiver → mpv ← yt-dlp) ─┐
 phone ─AirPlay▶ shairport-sync ───────────────────────────────────┼─▶ PipeWire ─▶ USB speaker
 phone ───BT───▶ BlueZ A2DP sink ──────────────────────────────────┘      │
                                                                         monitor
        now-playing JSON (cast / airplay / bluetooth) ──▶ piplayer-orb ◀────┘
                                                            │
                                                  DRM/KMS ──▶ display
```

Everything is an independent systemd unit with `Restart=always`. See
**[ARCHITECTURE.md](ARCHITECTURE.md)** for the full design, the runtime contract and the
reasons behind each choice.

```
orb/     C + SDL2 + GLES2 renderer, systemd unit, snapshot/fuzz tests
cast/    YouTube / YouTube Music cast receiver (Node), mpv player, yt-dlp updater
audio/   PipeWire/WirePlumber config, AirPlay, Bluetooth sink + agent, metadata writers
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

The orb renders headless for screenshots and recordings (`--snapshot`, `--record`) using Mesa's
software renderer. [`docs/media/render.sh`](docs/media/render.sh) regenerates every image in
this README.

## Status and caveats

- Built for and tested on a **Raspberry Pi 5** with Raspberry Pi OS Lite (Trixie). Other Pis may
  work, but they're untested.
- YouTube casting relies on unofficial protocols and yt-dlp. YouTube changes break this from time
  to time, and the daily yt-dlp update usually fixes it. AirPlay and Bluetooth don't depend on
  YouTube at all.
- Not affiliated with or endorsed by Google, YouTube, Apple or Raspberry Pi Ltd. Use it in line
  with the terms of the services you play from.

## License

[MIT](LICENSE). Third-party components installed at build time keep their own licenses; see
[THIRD_PARTY.md](THIRD_PARTY.md).
