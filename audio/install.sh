#!/usr/bin/env bash
# PiPlayer audio component installer. Runs as root in the arm64 Trixie chroot
# with CWD = this directory. Idempotent. Starts nothing.
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST=/opt/piplayer/audio
export DEBIAN_FRONTEND=noninteractive

# --- never let package postinsts try to start daemons in the chroot ----------
made_policy=0
if [ ! -e /usr/sbin/policy-rc.d ]; then
  printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
  chmod +x /usr/sbin/policy-rc.d
  made_policy=1
fi
trap '[ "$made_policy" = 1 ] && rm -f /usr/sbin/policy-rc.d' EXIT

# --- packages ----------------------------------------------------------------
apt-get update
apt-get install -y --no-install-recommends \
  pipewire pipewire-bin pipewire-pulse wireplumber libspa-0.2-bluetooth \
  pulseaudio-utils alsa-utils rtkit \
  bluez rfkill python3 python3-dbus python3-gi \
  shairport-sync avahi-daemon \
  dbus dbus-user-session

# --- code --------------------------------------------------------------------
install -d -m 0755 "$DEST" "$DEST/tests"
for f in bin/*.py bin/piplayer-shairport bin/piplayer-volume-init; do
  install -m 0755 "$SRC/$f" "$DEST/$(basename "$f")"
done
install -m 0644 "$SRC/config/shairport-sync.conf.in" "$DEST/shairport-sync.conf.in"
install -m 0644 "$SRC"/tests/*.py "$DEST/tests/" 2>/dev/null || true

# --- PipeWire / WirePlumber config (system-wide drop-ins) --------------------
install -d -m 0755 /etc/pipewire/pipewire.conf.d /etc/wireplumber/wireplumber.conf.d
install -m 0644 "$SRC/config/pipewire/10-piplayer.conf" /etc/pipewire/pipewire.conf.d/10-piplayer.conf
install -m 0644 "$SRC/config/wireplumber/51-piplayer-alsa.conf"  /etc/wireplumber/wireplumber.conf.d/
install -m 0644 "$SRC/config/wireplumber/52-piplayer-bluez.conf" /etc/wireplumber/wireplumber.conf.d/

# --- BlueZ main.conf (no main.conf.d support in 5.82: edit keys in place) ----
python3 - "$SRC/config/bluetooth/main.conf.settings" <<'PY'
import re, sys
conf = "/etc/bluetooth/main.conf"
settings = [l.strip().split("|", 2) for l in open(sys.argv[1])
            if l.strip() and not l.startswith("#")]
lines = open(conf).read().split("\n")
for sec, key, val in settings:
    hdr = "[%s]" % sec
    start = next((i for i, l in enumerate(lines) if l.strip() == hdr), None)
    if start is None:
        lines += ["", hdr]
        start = len(lines) - 1
    end = next((i for i in range(start + 1, len(lines)) if lines[i].startswith("[")), len(lines))
    pat = re.compile(r"^\s*#?\s*%s\s*=" % re.escape(key))
    idx = next((i for i in range(start + 1, end) if pat.match(lines[i])), None)
    # prefer an already-active line, else the first commented template line
    act = next((i for i in range(start + 1, end)
                if re.match(r"^\s*%s\s*=" % re.escape(key), lines[i])), idx)
    line = "%s = %s" % (key, val)
    if act is not None:
        lines[act] = line
    else:
        lines.insert(end if end == len(lines) else end, line)
open(conf, "w").write("\n".join(lines))
PY

# --- Wi-Fi power save off (dropouts for AirPlay/cast) ------------------------
install -d -m 0755 /etc/NetworkManager/conf.d
install -m 0644 "$SRC/config/networkmanager/99-piplayer-wifi-powersave.conf" \
  /etc/NetworkManager/conf.d/99-piplayer-wifi-powersave.conf

# --- systemd: user units -----------------------------------------------------
install -m 0644 "$SRC"/systemd/user/*.service /etc/systemd/user/
for u in pipewire pipewire-pulse wireplumber; do
  install -d -m 0755 "/etc/systemd/user/$u.service.d"
  install -m 0644 "$SRC/systemd/dropins/user-restart.conf" "/etc/systemd/user/$u.service.d/10-piplayer.conf"
done
systemctl --global enable \
  pipewire.socket pipewire-pulse.socket \
  pipewire.service pipewire-pulse.service wireplumber.service \
  piplayer-shairport.service piplayer-airplay-meta.service \
  piplayer-bt-agent.service piplayer-bt-nowplaying.service \
  piplayer-volume-init.service
# packages auto-enable these globally; we want neither (mpris-proxy duplicates our
# AVRCP writer, filter-chain adds a stray virtual sink)
systemctl --global disable mpris-proxy.service filter-chain.service 2>/dev/null || true

# --- systemd: system units ---------------------------------------------------
install -m 0644 "$SRC"/systemd/system/*.service /etc/systemd/system/
install -d -m 0755 /etc/systemd/system/bluetooth.service.d
install -m 0644 "$SRC/systemd/dropins/bluetooth.service.conf" /etc/systemd/system/bluetooth.service.d/10-piplayer.conf
# exactly one AirPlay instance: ours (user unit). Disable+mask the distro's.
systemctl disable shairport-sync.service 2>/dev/null || true
systemctl mask shairport-sync.service
systemctl enable bluetooth.service piplayer-bt-unblock.service avahi-daemon.service rtkit-daemon.service

echo "piplayer audio: install complete"
