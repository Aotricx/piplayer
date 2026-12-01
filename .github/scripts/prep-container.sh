#!/usr/bin/env bash
# CI helper: make a plain `debian:trixie` container look like the image builder's chroot
# right before the component installers run (see build/chroot-base.sh):
# user player (uid/gid 1000) + groups, /etc/piplayer/piplayer.env, systemctl available.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends ca-certificates systemd sudo
# never let package postinsts start daemons
printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
chmod +x /usr/sbin/policy-rc.d
groupadd -g 1000 player
for g in audio video render input bluetooth sudo adm systemd-journal; do getent group "$g" >/dev/null || groupadd -r "$g"; done
useradd -u 1000 -g 1000 -m -s /bin/bash -G audio,video,render,input,bluetooth,sudo,adm,systemd-journal player
install -d -m 755 /etc/piplayer /opt/piplayer
printf 'PIPLAYER_NAME="CI Test"\n' > /etc/piplayer/piplayer.env
