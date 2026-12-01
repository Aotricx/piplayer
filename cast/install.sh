#!/bin/bash
# PiPlayer cast component installer. Runs as root in the arm64 Trixie chroot, CWD = this dir.
# Idempotent. No systemd required (units are enabled via `systemctl --global enable` or,
# if systemctl is missing, by creating the same symlinks).
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST=/opt/piplayer/cast
PLAYER_USER=player

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends \
  nodejs npm mpv python3 python3-venv ca-certificates

# --- code -------------------------------------------------------------------
install -d -m 0755 /opt/piplayer "$DEST" "$DEST/src" "$DEST/bin"
install -m 0644 "$SRC"/src/*.js "$DEST/src/"
install -m 0755 "$SRC"/bin/update-ytdlp.sh "$DEST/bin/"
install -m 0644 "$SRC/package.json" "$SRC/package-lock.json" "$DEST/"

# Dependencies (committed lockfile => reproducible). Root-owned, read-only for the service.
( cd "$DEST" && npm ci --omit=dev --no-audit --no-fund )
# Expose the YouTube Music "Link with TV code" service (non-fatal if the lib layout changes).
install -d "$DEST/scripts"
install -m 0644 "$SRC/scripts/patch-lib.mjs" "$DEST/scripts/"
node "$DEST/scripts/patch-lib.mjs" "$DEST"

# --- yt-dlp venv (owned by the service user so the daily updater can run unprivileged) ---
if [ ! -x "$DEST/venv/bin/pip" ]; then
  rm -rf "$DEST/venv"
  python3 -m venv "$DEST/venv"
fi
"$DEST/venv/bin/pip" install --disable-pip-version-check --no-input -U pip
# [default] brings yt-dlp-ejs (YouTube JS challenge solver scripts), curl_cffi, certifi, etc.
"$DEST/venv/bin/pip" install --disable-pip-version-check --no-input -U "yt-dlp[default]"
if id "$PLAYER_USER" >/dev/null 2>&1; then
  chown -R "$PLAYER_USER:$PLAYER_USER" "$DEST/venv"
else
  echo "WARNING: user $PLAYER_USER does not exist yet; venv left root-owned (updater will fail)" >&2
fi

# Smoke-check the toolchain that YouTube extraction needs.
"$DEST/venv/bin/yt-dlp" --version
node --version
mpv --version | head -n1

# --- systemd user units -------------------------------------------------------
install -d -m 0755 /etc/systemd/user
install -m 0644 "$SRC"/systemd/piplayer-cast.service \
                "$SRC"/systemd/piplayer-cast-update.service \
                "$SRC"/systemd/piplayer-cast-update.timer /etc/systemd/user/

if command -v systemctl >/dev/null 2>&1; then
  systemctl --global enable piplayer-cast.service piplayer-cast-update.timer
else
  install -d /etc/systemd/user/default.target.wants /etc/systemd/user/timers.target.wants
  ln -sf /etc/systemd/user/piplayer-cast.service /etc/systemd/user/default.target.wants/piplayer-cast.service
  ln -sf /etc/systemd/user/piplayer-cast-update.timer /etc/systemd/user/timers.target.wants/piplayer-cast-update.timer
fi

# Persistent state dir (pairing/screen data) is created by the service in the user's home.
if id "$PLAYER_USER" >/dev/null 2>&1; then
  home="$(getent passwd "$PLAYER_USER" | cut -d: -f6)"
  install -d -o "$PLAYER_USER" -g "$PLAYER_USER" -m 0755 "$home/.local" "$home/.local/share" "$home/.local/share/piplayer"
  install -d -o "$PLAYER_USER" -g "$PLAYER_USER" -m 0700 "$home/.local/share/piplayer/cast"
fi

# Keep the image small.
apt-get clean
rm -rf /root/.npm
echo "piplayer-cast installed."
