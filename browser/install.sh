#!/usr/bin/env bash
# piplayer-browser installer. Runs as root in the arm64 Trixie chroot, CWD = this directory.
# Idempotent. Starts nothing. See ../ARCHITECTURE.md ("Browser mode").
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST=/opt/piplayer/browser

# --- never let package postinsts try to start daemons in the chroot ---------------------
made_policy=0
if [ ! -e /usr/sbin/policy-rc.d ]; then
  printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d; chmod +x /usr/sbin/policy-rc.d; made_policy=1
fi
trap '[ "$made_policy" = 1 ] && rm -f /usr/sbin/policy-rc.d' EXIT

# --- apt: Raspberry Pi OS already ships the archive.raspberrypi.com source (its chromium and labwc
#     builds are what the Pi runs). On a plain Debian Trixie (CI / container tests) add it. ----------
apt-get update
if ! grep -rqs 'archive.raspberrypi.com' /etc/apt/sources.list /etc/apt/sources.list.d; then
  apt-get install -y --no-install-recommends ca-certificates curl
  tmp="$(mktemp -d)"
  curl -fsSL https://archive.raspberrypi.com/debian/dists/trixie/main/binary-arm64/Packages.gz | gzip -dc > "$tmp/P"
  fn="$(awk '/^Package: raspberrypi-archive-keyring$/{f=1} f&&/^Filename:/{print $2; exit}' "$tmp/P")"
  [ -n "$fn" ] || { echo "cannot find raspberrypi-archive-keyring" >&2; exit 1; }
  curl -fsSL "https://archive.raspberrypi.com/debian/$fn" -o "$tmp/k.deb"
  dpkg-deb -x "$tmp/k.deb" "$tmp/k"
  install -m 0644 "$tmp/k/usr/share/keyrings/raspberrypi-archive-keyring.pgp" /usr/share/keyrings/raspberrypi-archive-keyring.gpg
  echo 'deb [signed-by=/usr/share/keyrings/raspberrypi-archive-keyring.gpg] http://archive.raspberrypi.com/debian/ trixie main' \
    > /etc/apt/sources.list.d/raspi.list
  rm -rf "$tmp"
  apt-get update
fi

# --- packages ---------------------------------------------------------------------------------
# chromium: the real browser. labwc: wlroots compositor (Raspberry Pi OS's own default).
# swayidle: screensaver timer. wayland-utils: compositor health probe. dmz-cursor-theme: a visible
# mouse pointer. seatd: lets the compositor take the GPU and input devices as user player (no root,
# no logind session). wlrctl + wtype: close Chromium's window cleanly when leaving browser mode.
# python3-evdev: the always-on key listener; python3-dbus/gi: MPRIS bridge.
# Mesa/EGL/GBM: GPU path for Chromium and the orb. rpi-chromium-mods is deliberately NOT installed
# (it forces renderer accessibility on, which costs CPU, and installs ad-hoc first-run state).
apt-get install -y --no-install-recommends \
    chromium chromium-sandbox labwc seatd swayidle wayland-utils wlrctl wtype dmz-cursor-theme xkb-data \
    python3 python3-evdev python3-dbus python3-gi dbus dbus-user-session \
    libgl1-mesa-dri libegl1 libgles2 libgbm1 libwayland-egl1 \
    fonts-liberation fonts-noto-color-emoji fonts-dejavu-core \
    sudo procps util-linux curl ca-certificates

# --- code ---------------------------------------------------------------------------------------
install -d -m 0755 /opt/piplayer "$DEST" "$DEST/bin" "$DEST/labwc" "$DEST/tests"
# the "Orb" button extension (loaded by piplayer-session-apps with --load-extension); replaced wholesale
# so a file dropped in a newer version does not linger
rm -rf "$DEST/extension"; install -d -m 0755 "$DEST/extension" "$DEST/extension/icons"
install -m 0644 "$SRC"/extension/*.js "$SRC"/extension/manifest.json "$DEST/extension/"
install -m 0644 "$SRC"/extension/icons/*.png "$DEST/extension/icons/"
python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$DEST/extension/manifest.json"
for f in "$SRC"/bin/*; do [ -f "$f" ] || continue; install -m 0755 "$f" "$DEST/bin/$(basename "$f")"; done
install -m 0644 "$SRC"/config/labwc/* "$DEST/labwc/"
install -m 0644 "$SRC"/tests/*.py "$DEST/tests/" 2>/dev/null || true
python3 -m py_compile "$DEST/bin/piplayer-input" "$DEST/bin/piplayer-mpris-bridge" 2>/dev/null || true
find "$DEST" -name __pycache__ -type d -prune -exec rm -rf {} + 2>/dev/null || true

# --- Chromium managed policy (no prompts, no sync/sign-in nags, music.youtube.com home) --------------
install -d -m 0755 /etc/chromium/policies/managed
install -m 0644 "$SRC/config/chromium-policy.json" /etc/chromium/policies/managed/piplayer.json
python3 -c 'import json,sys; json.load(open(sys.argv[1]))' /etc/chromium/policies/managed/piplayer.json

# --- native messaging host for the Orb button: where Debian/Raspberry Pi OS Chromium looks ------------
install -d -m 0755 /etc/chromium/native-messaging-hosts
install -m 0644 "$SRC/config/com.piplayer.orb.json" /etc/chromium/native-messaging-hosts/com.piplayer.orb.json
python3 -c 'import json,sys; json.load(open(sys.argv[1]))' /etc/chromium/native-messaging-hosts/com.piplayer.orb.json

# --- let player switch modes without a password (also covered by the base NOPASSWD rule) -------------
install -d -m 0750 /etc/sudoers.d
printf 'player ALL=(root) NOPASSWD: /usr/bin/systemctl start --no-block piplayer-browser.service, /usr/bin/systemctl start --no-block piplayer-orb.service\n' \
  > /etc/sudoers.d/020_piplayer-browser
chmod 0440 /etc/sudoers.d/020_piplayer-browser
visudo -cf /etc/sudoers.d/020_piplayer-browser

# --- systemd: system units ----------------------------------------------------------------------------
install -m 0644 "$SRC"/systemd/piplayer-browser.service "$SRC"/systemd/piplayer-input.service /etc/systemd/system/
# piplayer-browser is started on demand (key press / ./piplayer browser), never at boot. The input
# listener runs always: any key -> browser mode from the orb; Ctrl+Alt+Backspace -> orb from the browser.
systemctl enable piplayer-input.service seatd.service
echo "piplayer-browser installed"
