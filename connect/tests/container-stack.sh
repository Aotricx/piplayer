#!/bin/bash
# Test harness (not shipped to the Pi): bring up the audio + connect stack as user `player`
# inside a Debian Trixie container that already ran connect/install.sh. Needs dbus + avahi
# running as root first.   docker exec -d -u player <ctr> dbus-run-session -- bash container-stack.sh
set -u
export XDG_RUNTIME_DIR=/run/user/1000
LOG=${LOG:-/tmp/stack}; mkdir -p "$LOG"
set -a; . /etc/piplayer/piplayer.env; set +a
[ -r /tmp/ca.pem ] && export SSL_CERT_FILE=/tmp/ca.pem   # optional extra CA (networks that inspect HTTPS)
pipewire >"$LOG/pipewire.log" 2>&1 &
sleep 1
wireplumber >"$LOG/wireplumber.log" 2>&1 &
pipewire-pulse >"$LOG/pipewire-pulse.log" 2>&1 &
sleep 2
pactl load-module module-null-sink sink_name=testsink sink_properties=device.description=Test >"$LOG/null-sink.log" 2>&1
pactl set-default-sink testsink
C=/opt/piplayer/connect
$C/piplayer-spotify >"$LOG/spotify.log" 2>&1 &
python3 -u $C/spotify_meta.py >"$LOG/spotify-meta.log" 2>&1 &
$C/piplayer-upnp >"$LOG/upnp.log" 2>&1 &
python3 -u $C/upnp_meta.py >"$LOG/upnp-meta.log" 2>&1 &
python3 -u $C/exclusive.py >"$LOG/exclusive.log" 2>&1 &
wait
