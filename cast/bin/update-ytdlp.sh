#!/bin/bash
# Upgrade yt-dlp in the cast venv. Runs as the `player` user (venv is owned by it).
# yt-dlp is spawned per track by the receiver, so a new version is used from the next
# track on without any restart; we still restart the receiver afterwards, but only when
# nothing is playing, so the whole process tree comes up clean on the new version.
set -uo pipefail
VENV=/opt/piplayer/cast/venv
RUNDIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/piplayer"
NP="$RUNDIR/nowplaying-cast.json"

before=$("$VENV/bin/yt-dlp" --version 2>/dev/null || echo none)
echo "yt-dlp before: $before"

if ! "$VENV/bin/pip" install --disable-pip-version-check --quiet --no-input -U "yt-dlp[default]"; then
  echo "pip upgrade failed (offline?); keeping $before" >&2
  exit 0
fi

after=$("$VENV/bin/yt-dlp" --version 2>/dev/null || echo broken)
if [ "$after" = broken ]; then
  echo "new yt-dlp does not run; rolling back to $before" >&2
  [ "$before" != none ] && "$VENV/bin/pip" install --disable-pip-version-check --quiet --no-input "yt-dlp==$before"
  exit 1
fi
echo "yt-dlp after: $after"
[ "$before" = "$after" ] && exit 0

# Changed: restart the receiver only if it is idle (not playing or paused).
state=stopped
if [ -f "$NP" ]; then
  state=$(sed -n 's/.*"state":"\([a-z]*\)".*/\1/p' "$NP" | head -n1)
fi
if [ "$state" = playing ] || [ "$state" = paused ]; then
  echo "receiver is $state; not restarting (new yt-dlp is used from the next track anyway)"
else
  echo "receiver idle; restarting piplayer-cast"
  systemctl --user restart piplayer-cast.service || true
fi
