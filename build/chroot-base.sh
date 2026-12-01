#!/usr/bin/env bash
# Runs as root inside the arm64 Trixie chroot (no systemd/dbus running).
# `base.sh`            -> base appliance setup
# `base.sh --finalize` -> cleanup / first-boot state (after component installers)
set -euo pipefail
set +x
export DEBIAN_FRONTEND=noninteractive
B=/tmp/piplayer-build
APT_OPTS=(-y -o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-confdef)

finalize() {
  echo "[base] finalize"
  apt-get clean
  rm -rf /var/lib/apt/lists/* /var/cache/apt/*.bin /var/cache/debconf/*-old /var/lib/dpkg/*-old
  rm -rf /tmp/piplayer-src /root/.cache /root/.bash_history /home/player/.cache /home/player/.bash_history
  find /var/log -type f -exec truncate -s 0 {} + 2>/dev/null || true
  rm -rf /var/log/journal /var/lib/systemd/random-seed /var/lib/dhcp/* /var/lib/NetworkManager/*.lease 2>/dev/null || true
  # SSH host keys must be unique per device: remove whatever package postinsts generated.
  # (regenerate_ssh_host_keys.service + sshd-keygen.service create them on first boot.)
  rm -f /etc/ssh/ssh_host_*
  # first-boot state: systemd treats "uninitialized" machine-id as first boot
  # (ConditionFirstBoot=yes -> regenerate_ssh_host_keys, rpi-resize/growfs, machine-id commit)
  rm -f /var/lib/dbus/machine-id
  chmod 644 /etc/machine-id 2>/dev/null || true
  printf 'uninitialized\n' > /etc/machine-id
  chmod 444 /etc/machine-id
  # cloud-init: make sure it stayed disabled, owned by nothing else
  test -f /etc/cloud/cloud-init.disabled
  ls -la /etc/machine-id
}
if [ "${1:-}" = "--finalize" ]; then finalize; exit 0; fi

echo "[base] apt update + full-upgrade"
apt-get update
apt-get "${APT_OPTS[@]}" full-upgrade
apt-get "${APT_OPTS[@]}" install --no-install-recommends sudo rfkill avahi-daemon openssh-server network-manager

echo "[base] user player (uid/gid 1000)"
# stock image ships a placeholder "pi" user/group at 1000 (cloud-init default user); replace it
if U=$(getent passwd 1000 | cut -d: -f1) && [ -n "$U" ]; then userdel "$U" 2>/dev/null || true; rm -rf "/home/${U:?}"; fi
if G=$(getent group 1000 | cut -d: -f1) && [ -n "$G" ]; then groupdel "$G"; fi
groupadd -g 1000 player
for g in audio video render input bluetooth sudo adm systemd-journal; do getent group $g >/dev/null || groupadd -r $g; done
useradd -u 1000 -g 1000 -m -s /bin/bash -c "PiPlayer" -G audio,video,render,input,bluetooth,sudo,adm,systemd-journal player
if [ -s $B/pw.hash ]; then
  printf 'player:%s\n' "$(cat $B/pw.hash)" | chpasswd -e
else
  passwd -l player >/dev/null   # no PLAYER_PASSWORD: SSH-key-only account
fi
passwd -l root >/dev/null
printf 'player ALL=(ALL) NOPASSWD:ALL\n' > /etc/sudoers.d/010_player-nopasswd
chmod 440 /etc/sudoers.d/010_player-nopasswd
visudo -cf /etc/sudoers.d/010_player-nopasswd
install -d -m 700 -o player -g player /home/player/.ssh
install -m 600 -o player -g player $B/authorized_keys /home/player/.ssh/authorized_keys
install -d -m 755 /var/lib/systemd/linger
: > /var/lib/systemd/linger/player

echo "[base] ssh (key auth only)"
install -d /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/00-piplayer.conf <<'EOF'
# PiPlayer: key-only SSH. Loaded first, so these win over later drop-ins.
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
PubkeyAuthentication yes
Banner none
EOF
systemctl enable ssh.service
systemctl disable ssh.socket 2>/dev/null || true
rm -f /etc/ssh/ssh_host_*   # postinst may have generated keys; first boot makes fresh ones

echo "[base] hostname + avahi"
HOSTNAME_NEW=$(cat $B/hostname)
echo "$HOSTNAME_NEW" > /etc/hostname
cat > /etc/hosts <<EOF
127.0.0.1	localhost
127.0.1.1	$HOSTNAME_NEW
::1		localhost ip6-localhost ip6-loopback
ff02::1		ip6-allnodes
ff02::2		ip6-allrouters
EOF
systemctl enable avahi-daemon.service

echo "[base] locale/timezone/keyboard (no first-boot wizard prompts)"
TZ_NAME=$(cat $B/timezone)
ln -sf "/usr/share/zoneinfo/$TZ_NAME" /etc/localtime
echo "$TZ_NAME" > /etc/timezone
printf 'LANG=C.UTF-8\n' > /etc/locale.conf
printf 'LANG=C.UTF-8\n' > /etc/default/locale
sed -i 's/^XKBLAYOUT=.*/XKBLAYOUT="us"/' /etc/default/keyboard 2>/dev/null || true

echo "[base] Wi-Fi (NetworkManager keyfile) + regulatory domain + rfkill"
if [ -s $B/ssid ]; then
  . $B/nmkeyfile.sh
  SSID_BYTES=$(nm_ssid_bytes < $B/ssid)   # byte-list form: safe for ';', backslash, spaces, UTF-8
  PSK_ESC=$(nm_escape_str < $B/psk)
  UUID=$(cat /proc/sys/kernel/random/uuid)
  install -d -m 755 /etc/NetworkManager/system-connections
  F=/etc/NetworkManager/system-connections/piplayer-wifi.nmconnection
  umask 077
  cat > $F <<EOF
[connection]
id=piplayer-wifi
uuid=$UUID
type=wifi
autoconnect=true
autoconnect-priority=100
# 0 = retry forever: after a power cut the router often boots slower than the Pi.
autoconnect-retries=0

[wifi]
mode=infrastructure
ssid=$SSID_BYTES

[wifi-security]
key-mgmt=wpa-psk
psk=$PSK_ESC

[ipv4]
method=auto

[ipv6]
addr-gen-mode=default
method=auto

[proxy]
EOF
  umask 022
  chown root:root $F; chmod 600 $F
  unset SSID_BYTES PSK_ESC
else
  echo "[base] no WIFI_SSID configured: skipping Wi-Fi profile (Ethernet only)"
fi
cat > /etc/NetworkManager/conf.d/10-piplayer-wifi.conf <<'EOF'
[connection]
# streaming audio: keep the radio awake (power-save adds latency/dropouts)
wifi.powersave = 2
EOF
install -d /var/lib/NetworkManager
printf '[main]\nNetworkingEnabled=true\nWirelessEnabled=true\nWWANEnabled=true\n' > /var/lib/NetworkManager/NetworkManager.state
# Pi OS ships rfkill default_state=0 (radios off until a country is set). We set the country
# on the kernel cmdline, so default to unblocked.
cat > /etc/modprobe.d/rfkill_default.conf <<'EOF'
options rfkill default_state=1
EOF
systemctl enable NetworkManager.service

echo "[base] /etc/piplayer/piplayer.env"
install -d -m 755 /etc/piplayer /opt/piplayer
printf 'PIPLAYER_NAME="%s"\n' "$(cat $B/devname)" > /etc/piplayer/piplayer.env
chmod 644 /etc/piplayer/piplayer.env

echo "[base] journald volatile + watchdog"
install -d /etc/systemd/journald.conf.d /etc/systemd/system.conf.d
cat > /etc/systemd/journald.conf.d/50-piplayer.conf <<'EOF'
[Journal]
Storage=volatile
RuntimeMaxUse=32M
RuntimeMaxFileSize=4M
MaxLevelStore=info
ForwardToSyslog=no
EOF
cat > /etc/systemd/system.conf.d/50-piplayer-watchdog.conf <<'EOF'
[Manager]
# Pi 5 bcm2835-wdt max timeout is ~15s; systemd pets it, a hung PID 1/kernel => hard reset
RuntimeWatchdogSec=15
RebootWatchdogSec=2min
EOF

echo "[base] fstab noatime"
grep -qE '^PARTUUID=\S+\s+/\s+ext4\s+\S*noatime' /etc/fstab || sed -i -E 's|^(PARTUUID=\S+\s+/\s+ext4\s+)(\S+)|\1\2,noatime|' /etc/fstab
sed -i -E 's|^(PARTUUID=\S+\s+/boot/firmware\s+vfat\s+)defaults(\s)|\1defaults,noatime\2|' /etc/fstab
cat /etc/fstab

echo "[base] kernel cmdline + config.txt"
CL=/boot/firmware/cmdline.txt
LINE=$(tr -d '\n' < $CL)
for k in quiet loglevel logo.nologo vt.global_cursor_default consoleblank cfg80211.ieee80211_regdom rfkill.default_state; do
  LINE=$(printf '%s' "$LINE" | sed -E "s/(^| )$k(=[^ ]*)?//g")
done
LINE="$LINE quiet loglevel=3 logo.nologo vt.global_cursor_default=0 consoleblank=0 cfg80211.ieee80211_regdom=$(cat $B/country) rfkill.default_state=1"
printf '%s\n' "$(printf '%s' "$LINE" | tr -s ' ' | sed 's/^ //')" > $CL
cat $CL
CFG=/boot/firmware/config.txt
if ! grep -q '^disable_splash=' $CFG; then
  LASTSEC=$(grep -E '^\[.*\]' $CFG | tail -1)
  { echo; echo "# PiPlayer"; [ "$LASTSEC" = "[all]" ] || echo "[all]"; echo "disable_splash=1"; echo "boot_delay=0"; } >> $CFG
fi
sed -i 's/^camera_auto_detect=1/camera_auto_detect=0/' $CFG
# NOTE: dtoverlay=vc4-kms-v3d stays; no hdmi_group/hdmi_mode/hdmi_force_hotplug (EDID picks 1680x1050).
grep -nE 'hdmi_(group|mode|force)|vc4' $CFG || true

echo "[base] first boot: no wizard, cloud-init off"
# cloud-init would (re)create users/ssh/network/hostname from /boot/firmware/{user-data,network-config};
# everything is already baked, so turn it off rather than keep a no-op config in sync.
# The generator honours this file and enables none of the cloud-init units.
mkdir -p /etc/cloud && touch /etc/cloud/cloud-init.disabled
# interactive "enter new username" dialog (userconfig) + systemd first-boot wizard
systemctl disable userconfig.service 2>/dev/null || true
systemctl mask userconfig.service systemd-firstboot.service
# keep regenerate_ssh_host_keys.service + rpi-resize.service (ConditionFirstBoot) enabled
systemctl is-enabled regenerate_ssh_host_keys.service rpi-resize.service || true

echo "[base] disable appliance-irrelevant services"
for u in apt-daily.timer apt-daily-upgrade.timer apt-listchanges.timer man-db.timer e2scrub_all.timer dpkg-db-backup.timer logrotate.timer; do
  systemctl disable "$u" 2>/dev/null || true
done
systemctl mask apt-daily.service apt-daily-upgrade.service 2>/dev/null || true
systemctl disable udisks2.service 2>/dev/null || true
systemctl --global disable rpi-connect.service rpi-connect-wayvnc.service rpi-connect-wayvnc-watcher.path 2>/dev/null || true
systemctl disable rpi-connect-lite.service 2>/dev/null || true
echo "[base] done"
