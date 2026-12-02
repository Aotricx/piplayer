#!/usr/bin/env bash
# PiPlayer connect component installer: Spotify Connect (go-librespot) + UPnP/DLNA renderer
# (gmediarender) + now-playing writers. Runs as root in the arm64 Trixie chroot with
# CWD = this directory. Idempotent. Starts nothing.
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST=/opt/piplayer/connect
export DEBIAN_FRONTEND=noninteractive

# go-librespot: not packaged in Debian/RPi OS (and upstream librespot has had no release
# since Nov 2025), so use the project's prebuilt arm64 release, pinned + sha256-checked.
GL_VERSION=v0.10.7
GL_SHA256=1959a87033c5d8ff012e6f8acd1ca1994234104455d9796b688c8d2193e7f28b
GL_URL="https://github.com/devgianlu/go-librespot/releases/download/$GL_VERSION/go-librespot_linux_arm64.tar.gz"

[ "$(dpkg --print-architecture)" = arm64 ] || { echo "piplayer connect: arm64 only" >&2; exit 1; }

# --- never let package postinsts try to start daemons in the chroot ----------
made_policy=0
if [ ! -e /usr/sbin/policy-rc.d ]; then
  printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
  chmod +x /usr/sbin/policy-rc.d
  made_policy=1
fi
tmp="$(mktemp -d)"
trap '[ "$made_policy" = 1 ] && rm -f /usr/sbin/policy-rc.d; rm -rf "$tmp"' EXIT

# --- packages ----------------------------------------------------------------
apt-get update
apt-get install -y --no-install-recommends \
  gmediarender \
  gstreamer1.0-plugins-base gstreamer1.0-plugins-good gstreamer1.0-plugins-ugly \
  gstreamer1.0-libav gstreamer1.0-pulseaudio \
  libasound2t64 avahi-daemon iproute2 \
  python3 python3-websockets ca-certificates curl

# --- go-librespot (pinned) ---------------------------------------------------
install -d -m 0755 /opt/piplayer "$DEST"
if [ "$(cat "$DEST/go-librespot.version" 2>/dev/null || true)" != "$GL_VERSION" ] || [ ! -x "$DEST/go-librespot" ]; then
  tarball="${PIPLAYER_GOLIBRESPOT_TARBALL:-}"      # offline/test override
  if [ -z "$tarball" ]; then
    tarball="$tmp/go-librespot.tar.gz"
    curl -fsSL --retry 5 --retry-delay 3 -o "$tarball" "$GL_URL"
  fi
  echo "$GL_SHA256  $tarball" | sha256sum -c -
  mkdir "$tmp/x"
  tar -xzf "$tarball" -C "$tmp/x" go-librespot
  install -m 0755 "$tmp/x/go-librespot" "$DEST/go-librespot.new"
  mv "$DEST/go-librespot.new" "$DEST/go-librespot"
  echo "$GL_VERSION" > "$DEST/go-librespot.version"
fi
# smoke check: dynamic libs resolve (the binary has no --version; --help exits 0)
"$DEST/go-librespot" --help >/dev/null 2>&1 || { echo "go-librespot does not run" >&2; exit 1; }

# --- code --------------------------------------------------------------------
install -m 0755 "$SRC"/bin/*.py "$SRC/bin/piplayer-spotify" "$SRC/bin/piplayer-upnp" "$DEST/"
install -d -m 0755 "$DEST/tests"
install -m 0644 "$SRC"/tests/*.py "$DEST/tests/" 2>/dev/null || true
for plug in libgstpulseaudio libgstlibav libgstmpg123 libgstflac libgstisomp4 libgstaudioparsers; do
  ls /usr/lib/*/gstreamer-1.0/$plug.so >/dev/null 2>&1 || { echo "gstreamer plugin $plug missing" >&2; exit 1; }
done

# --- systemd: user units -----------------------------------------------------
install -d -m 0755 /etc/systemd/user
install -m 0644 "$SRC"/systemd/user/*.service /etc/systemd/user/
systemctl --global enable \
  piplayer-spotify.service piplayer-spotify-meta.service \
  piplayer-upnp.service piplayer-upnp-meta.service \
  piplayer-exclusive.service
# the Debian package ships a (sysv) system service for gmediarender: exactly one UPnP
# renderer, ours (user unit). Disable + mask the distro's.
systemctl disable gmediarender.service 2>/dev/null || true
update-rc.d -f gmediarender remove >/dev/null 2>&1 || true
systemctl mask gmediarender.service

# persistent state (Spotify credentials, UPnP uuid) lives in the player's home
if id player >/dev/null 2>&1; then
  home="$(getent passwd player | cut -d: -f6)"
  install -d -o player -g player -m 0755 "$home/.local" "$home/.local/state" "$home/.local/state/piplayer"
  install -d -o player -g player -m 0700 "$home/.local/state/piplayer/spotify"
fi

apt-get clean
echo "piplayer connect: install complete"
