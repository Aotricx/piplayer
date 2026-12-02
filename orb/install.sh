#!/usr/bin/env bash
# piplayer-orb installer. Runs as root in the arm64 Trixie chroot, CWD = this directory.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

apt-get update
GLES_DEV=libgles-dev
apt-cache show "$GLES_DEV" >/dev/null 2>&1 || GLES_DEV=libgles2-mesa-dev
command -v systemctl >/dev/null || apt-get install -y --no-install-recommends systemd
apt-get install -y --no-install-recommends \
    build-essential pkg-config \
    libsdl2-dev libsdl2-ttf-dev libsdl2-image-dev "$GLES_DEV" libegl-dev libgbm-dev \
    libgl1-mesa-dri libegl1 libgles2 libgbm1 libdrm2 \
    libwayland-egl1 libwayland-client0 libwayland-cursor0 libxkbcommon0 libdecor-0-0 \
    pulseaudio-utils fonts-inter fonts-dejavu-core fonts-droid-fallback

install -d -m 0755 /opt/piplayer/orb
read -rd "" -a SDL <<<"$(sdl2-config --cflags --libs)" || true
gcc -O2 -Wall -Wextra -o /opt/piplayer/orb/piplayer-orb.new "$HERE/orb.c" \
    "${SDL[@]}" -lSDL2_ttf -lSDL2_image -lGLESv2 -lm
mv -f /opt/piplayer/orb/piplayer-orb.new /opt/piplayer/orb/piplayer-orb
chmod 0755 /opt/piplayer/orb/piplayer-orb

install -m 0644 "$HERE/piplayer-orb.service" /etc/systemd/system/piplayer-orb.service

# The orb owns tty1/the display: no login prompt there.
systemctl mask getty@tty1.service
systemctl disable getty@tty1.service 2>/dev/null || true
systemctl enable piplayer-orb.service

# Console cursor must never blink over the orb (also add vt.global_cursor_default=0
# to /boot/firmware/cmdline.txt; the service also zeroes fbcon blink at start).
install -d -m 0755 /etc/tmpfiles.d
echo 'w /sys/class/graphics/fbcon/cursor_blink - - - - 0' > /etc/tmpfiles.d/piplayer-orb-cursor.conf
echo "piplayer-orb installed"
