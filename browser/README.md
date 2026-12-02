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
- **The "Orb" button** (`extension/`): a mouse user can click instead of pressing F9. A tiny MV3
  extension adds a floating **Orb** pill to every http(s) page and a pinned toolbar icon; both ask
  the service worker, which calls the native messaging host `bin/piplayer-orb-host`
  (`com.piplayer.orb`), which runs `piplayer-orb-overlay show`. Details below.
- **No ad blocker.** uBlock Origin Lite (Manifest V3) cannot reliably block YouTube's first-party
  in-stream ads, so it would be an extra moving part (web-store download at first run) for little gain.

## The Orb button extension
- **Placement.** `position: fixed`, 22 px from the right edge and, on music.youtube.com, 88 px above
  the bottom (YouTube Music's player bar is 72 px); 16 px elsewhere. The bar's controls, the top-right
  cast/avatar icons and the left sidebar are all left alone, and the bottom-right corner above the
  bar has no control of its own. It is dimmed (50 %) until hovered, lives in a shadow root
  so page CSS cannot touch it, and hides while any element is fullscreen (video). Top frame only.
- **Why `show`, not `toggle`.** The host only ever runs `piplayer-orb-overlay show` (the only command it
  accepts), so a click while the overlay is already up cannot hide it. The host also passes
  `PIPLAYER_OVERLAY_GRACE=1.5`: input is ignored for the first 1.5 s (default 0.8 s) so the hand that
  just clicked, still moving off the mouse, does not dismiss the orb at once.
- **Loading.** Debian's Chromium is unbranded, so it still honours `--load-extension` (branded Chrome
  137+ dropped it). `piplayer-session-apps` passes `--load-extension=/opt/piplayer/browser/extension`;
  the e2e proves the service worker runs under the fixed ID (Chromium 156 on Trixie arm64). If a
  future Chromium drops the flag, the fallback is a packed CRX plus `ExtensionInstallForcelist`
  (policy) with a `file://` update manifest. Nothing needs the Web Store.
- **Fixed ID.** `manifest.json` carries a public `key`, so the ID is always
  `kckafbaeffkpobofheokajphiaplkfof`; that ID is in the host manifest's `allowed_origins`, in
  `chromium-policy.json` (`ExtensionSettings` -> `toolbar_pin: force_pinned`) and in the host (it
  refuses any other caller origin). `test_orb_host.py` checks that these agree with the key.
- **Native host.** `config/com.piplayer.orb.json` is installed to
  `/etc/chromium/native-messaging-hosts/` (the system path Debian/Raspberry Pi OS Chromium reads).
  Chromium starts the host from its own process, so it inherits `WAYLAND_DISPLAY`/`XDG_RUNTIME_DIR`
  (the host falls back to `/run/piplayer-browser/wayland-display`).
- **A tab opened before the extension registered** (fast start page at launch) would miss the declared
  content script, so the service worker also injects `content.js` into open tabs on every start.

## Layout
| file | role |
|---|---|
| `systemd/piplayer-browser.service` | the session unit (Conflicts/OnFailure/OnSuccess/notify/watchdog) |
| `systemd/piplayer-input.service`, `bin/piplayer-input` | evdev listener: key/click -> browser mode, Ctrl+Alt+Backspace -> orb, `input.json` |
| `bin/piplayer-browser-session` | env + `exec labwc -S piplayer-session-apps` |
| `bin/piplayer-session-apps` | under labwc: READY, watchdog feeder, swayidle, MPRIS bridge, Chromium supervisor |
| `bin/piplayer-browser-stop` | ExecStop: let Chromium flush its profile (the Google sign-in) before the cgroup dies |
| `bin/piplayer-orb-overlay` | `show\|hide\|toggle` the orb overlay (F9) |
| `bin/piplayer-orb-host` | native messaging host of the Orb button: `{"cmd":"show"}` -> `piplayer-orb-overlay show` |
| `extension/` | the Orb button extension (MV3: `manifest.json` with fixed-ID key, `content.js`, `background.js`, icons) |
| `config/com.piplayer.orb.json` | native messaging host manifest (`/etc/chromium/native-messaging-hosts/`) |
| `bin/piplayer-mode` | `browser\|orb` via `sudo -n systemctl start --no-block` |
| `bin/piplayer-mpris-bridge` | Chromium MPRIS -> `nowplaying-browser.json` (+ art) |
| `config/labwc/` | `rc.xml` (F9, Ctrl+F9, Ctrl+Alt+Backspace, Alt+F4), empty menu, cursor theme |
| `config/chromium-policy.json` | managed policy: no password/translate/sign-in/sync prompts, start page, pins the Orb icon |

## Tests
- Unit: `cd tests && python3 -m unittest -v test_input test_orb_host` (the native host: framing, the
  `show`-only rule, caller check, ID/manifest consistency) and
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
  Section F is the Orb button: extension loaded, button on the page (and on the real music.youtube.com in A)
  and in the corner, hidden in fullscreen, a real pointer click on it and on the pinned toolbar icon each
  start the overlay through the native host, the extension's own `sendNativeMessage` works, `show` on a
  visible overlay keeps it. It drives Chromium over the DevTools port (`tests/e2e/cdp.py`,
  python3-websockets); `RIG_ONLY=1 tests/e2e/ci.sh` leaves the rig up for poking.
- Not covered anywhere off-hardware: DRM master transfer (KMSDRM orb <-> wlroots DRM backend), V3D GPU
  acceleration in Chromium and real evdev devices.
