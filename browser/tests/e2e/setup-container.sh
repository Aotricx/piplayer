#!/bin/bash
# Run by ci.sh. Inside a privileged systemd container (debian:trixie + orb/ + browser/ installed):
# make a headless rig: player user + PipeWire user session + drop-ins that swap the real display
# for wlroots' headless backend / SDL's offscreen driver. Everything else is the real units.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
for g in render input video audio; do getent group $g >/dev/null || groupadd -r $g; done
id player >/dev/null 2>&1 || useradd -u 1000 -m -s /bin/bash -G audio,video,render,input,sudo player
echo "player ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/010_player-nopasswd; chmod 440 /etc/sudoers.d/010_player-nopasswd
mkdir -p /var/lib/systemd/linger && touch /var/lib/systemd/linger/player
mkdir -p /etc/piplayer && echo "PIPLAYER_NAME=PiPlayer" > /etc/piplayer/piplayer.env
apt-get update >/dev/null
apt-get install -y --no-install-recommends pipewire pipewire-pulse wireplumber pulseaudio-utils wtype grim wlr-randr procps psmisc imagemagick python3-websockets >/dev/null
systemctl reset-failed || true
systemctl start user-runtime-dir@1000.service user@1000.service
sleep 3
runuser -u player -- env XDG_RUNTIME_DIR=/run/user/1000 systemctl --user start pipewire pipewire-pulse wireplumber
mkdir -p /dev/dri && touch /dev/dri/card0          # lets the orb unit's "wait for a DRM card" step pass
install -d /etc/systemd/system/piplayer-browser.service.d /etc/systemd/system/piplayer-orb.service.d
cat > /etc/systemd/system/piplayer-orb.service.d/test.conf <<'EOT'
[Service]
StandardInput=null
TTYPath=
TTYReset=no
TTYVHangup=no
TTYVTDisallocate=no
Environment=SDL_VIDEODRIVER=offscreen
ExecStart=
ExecStart=/opt/piplayer/orb/piplayer-orb --windowed 1280x800 --fake-audio song
EOT
cat > /usr/local/bin/wl <<'EOT'
#!/bin/bash
exec runuser -u player -- env XDG_RUNTIME_DIR=/run/user/1000 WAYLAND_DISPLAY=wayland-0 "$@"
EOT
chmod +x /usr/local/bin/wl
echo "rig ready"
