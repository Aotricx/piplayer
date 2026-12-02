# browser/: browser mode

A real Chromium on the Pi's own screen for YouTube Music (music.youtube.com), used with a USB
keyboard and mouse, with a hotkey to flip between the browser and the orb while the music keeps
playing. The runtime contract (units, files, keys, env) is in
[`../ARCHITECTURE.md`](../ARCHITECTURE.md#browser-mode); how to use it is in the top-level
[`README.md`](../README.md#browser-mode). This file is for whoever maintains it.

## Why this shape
- **No second desktop at boot.** The Pi still boots into the direct KMSDRM orb (`piplayer-orb`, the
  most robust path). Browser mode is a separate, on-demand session that takes the display over.
- **labwc**, because it is what Raspberry Pi OS itself ships for Pi 5 (wlroots, GLES2 via Mesa v3d),
  not a new bet. Xorg is not used.
- **The orb is a Wayland client** (`piplayer-orb --overlay`) started on demand, not a hidden window:
  zero GPU cost while you browse, and the process lifetime *is* the overlay's visibility.
- **seatd, not logind/PAM**, for GPU + input access: a `PAMName=` session moves the processes into a
  logind scope, outside the unit's cgroup, which silently breaks `Type=notify`, the watchdog and
  `KillMode=` (found in the container rig). With seatd everything stays in the unit.
- **Always falls back to the orb**: `OnSuccess=`/`OnFailure=piplayer-orb.service`, READY only once the
  compositor answers, a watchdog fed only while it answers, Chromium crash budget (3 in 2 minutes).
- **Why Chromium flags are few**: ozone=wayland, `--password-store=basic` (cookies persist, no keyring
  prompt), no first-run/crash-bubble/infobars, 100 MB cache on tmpfs, low-end-device mode below
  3 GB RAM. GPU raster/ANGLE-GLES come from Debian's `/etc/chromium.d` defaults. `rpi-chromium-mods`
  is deliberately not installed (it forces renderer accessibility on).
  Escape hatch if the GPU path misbehaves on real hardware: `PIPLAYER_BROWSER_FLAGS=--disable-gpu`
  in `/etc/piplayer/piplayer.env`.
- **No ad blocker.** uBlock Origin Lite (Manifest V3) cannot reliably block YouTube's first-party
  in-stream ads, so it would be an extra moving part (web-store download at first run) for little gain.

## Layout
| file | role |
|---|---|
| `systemd/piplayer-browser.service` | the session unit (Conflicts/OnFailure/OnSuccess/notify/watchdog) |
| `systemd/piplayer-input.service`, `bin/piplayer-input` | evdev listener: key/click -> browser mode, Ctrl+Alt+Backspace -> orb, `input.json` |
| `bin/piplayer-browser-session` | env + `exec labwc -S piplayer-session-apps` |
| `bin/piplayer-session-apps` | under labwc: READY, watchdog feeder, swayidle, MPRIS bridge, Chromium supervisor |
| `bin/piplayer-browser-stop` | ExecStop: let Chromium flush its profile (the Google sign-in) before the cgroup dies |
| `bin/piplayer-orb-overlay` | `show\|hide\|toggle` the orb overlay (F9) |
| `bin/piplayer-mode` | `browser\|orb` via `sudo -n systemctl start --no-block` |
| `bin/piplayer-mpris-bridge` | Chromium MPRIS -> `nowplaying-browser.json` (+ art) |
| `config/labwc/` | `rc.xml` (F9, Ctrl+F9, Ctrl+Alt+Backspace, Alt+F4), empty menu, cursor theme |
| `config/chromium-policy.json` | managed policy: no password/translate/sign-in/sync prompts, start page |

## Tests
- Unit: `cd tests && python3 -m unittest -v test_input` and
  `dbus-run-session -- python3 -m unittest -v test_mpris` (needs python3-evdev/dbus/gi).
  `test_input.UinputTests` (real virtual keyboard/mouse) is opt-in: `PIPLAYER_TEST_UINPUT=1`. It
  has crashed a virtual machine's kernel, so it is not part of the default run.
- End to end (headless, real units): `tests/e2e/ci.sh [screenshot-dir]` on an arm64 Docker host. It
  boots a privileged systemd container, installs `orb/` + `browser/`, builds the headless rig
  (`setup-container.sh`) and runs `run.sh`. CI runs it as the `browser-e2e` job. labwc
  runs on wlroots' headless backend (pixman), Chromium software-rendered; the checks cover hand-over,
  F9/Ctrl+F9, overlay, screensaver, crash/hang fallbacks, PipeWire audio, now-playing, cookie persistence
  (including a cookie set seconds before leaving, with a "Leave site?" page). `ONLY="D E" tests/e2e/ci.sh`
  runs just those sections.
- Not covered anywhere off-hardware: DRM master transfer (KMSDRM orb <-> wlroots DRM backend), V3D GPU
  acceleration in Chromium and real evdev devices.
