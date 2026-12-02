#!/usr/bin/env bash
# Host-side driver for the browser-mode end-to-end test: boots a throwaway privileged systemd
# container (arm64 debian:trixie), installs orb/ + browser/ the way the image builder does, builds
# the headless rig (setup-container.sh) and runs run.sh against the real units.
#   browser/tests/e2e/ci.sh [screenshot-dir]          (default: a temp dir)
#   ONLY="D E" browser/tests/e2e/ci.sh                run just those sections
#   RIG_ONLY=1 browser/tests/e2e/ci.sh                build the rig, leave the container running for poking (docker exec)
#   EXTRA_CA_FILE=ca.pem browser/tests/e2e/ci.sh      networks that inspect HTTPS
# Needs an arm64 Docker host and network access (apt, the Raspberry Pi archive, music.youtube.com).
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
SHOTS="${1:-$(mktemp -d)}"
NAME="piplayer-e2e-$$"
mkdir -p "$SHOTS"

docker build -q --platform linux/arm64 -t piplayer-e2e - >/dev/null <<'DOCKERFILE'
FROM debian:trixie
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    systemd systemd-sysv dbus dbus-user-session ca-certificates sudo && rm -rf /var/lib/apt/lists/*
STOPSIGNAL SIGRTMIN+3
DOCKERFILE

trap 'docker rm -f "$NAME" >/dev/null 2>&1 || true' EXIT
docker run -d --name "$NAME" --platform linux/arm64 --privileged --cgroupns=host \
  --tmpfs /run --tmpfs /run/lock -v /sys/fs/cgroup:/sys/fs/cgroup:rw -v "$REPO:/repo:ro" \
  piplayer-e2e /sbin/init >/dev/null

# systemd has to be up (tmp mounts, tmpfiles) before anything is copied or installed
docker exec "$NAME" systemctl is-system-running --wait >/dev/null 2>&1 || true

if [ -n "${EXTRA_CA_FILE:-}" ]; then
  docker cp "$EXTRA_CA_FILE" "$NAME:/usr/local/share/ca-certificates/extra.crt"
  docker exec "$NAME" update-ca-certificates >/dev/null
fi

docker exec "$NAME" bash -c '
  set -euo pipefail
  export DEBIAN_FRONTEND=noninteractive
  printf "#!/bin/sh\nexit 101\n" > /usr/sbin/policy-rc.d; chmod +x /usr/sbin/policy-rc.d
  mkdir -p /src && cp -a /repo/orb /repo/browser /src/
  # same order as the image builder; the player account has to exist for the units
  getent group player >/dev/null || groupadd -g 1000 player
  for g in audio video render input bluetooth; do getent group $g >/dev/null || groupadd -r $g; done
  id player >/dev/null 2>&1 || useradd -u 1000 -g 1000 -m -s /bin/bash -G audio,video,render,input,sudo player
  mkdir -p /etc/piplayer && echo "PIPLAYER_NAME=PiPlayer" > /etc/piplayer/piplayer.env
  for c in orb browser; do
    echo "== install $c"; (cd /src/$c && bash install.sh) > /tmp/install-$c.log 2>&1 || { tail -40 /tmp/install-$c.log; exit 1; }
  done
  rm -f /usr/sbin/policy-rc.d
  systemctl daemon-reload
  bash /src/browser/tests/e2e/setup-container.sh
  systemctl start seatd
' || { echo "e2e rig setup FAILED"; exit 1; }

if [ -n "${RIG_ONLY:-}" ]; then trap - EXIT; echo "rig container: $NAME"; exit 0; fi

rc=0
docker exec -e ONLY="${ONLY:-}" "$NAME" bash /src/browser/tests/e2e/run.sh || rc=$?
docker cp "$NAME:/shots/." "$SHOTS" 2>/dev/null || true
if [ $rc != 0 ]; then
  docker exec "$NAME" journalctl --no-pager -n 80 -u piplayer-browser -u piplayer-orb || true
fi
echo "screenshots: $SHOTS"
exit $rc
