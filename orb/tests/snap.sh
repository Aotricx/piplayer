#!/usr/bin/env bash
# Inside orbdev container with repo mounted at /src: builds and renders the snapshots.
set -e
cd /tmp || exit 1
read -rd "" -a SDL <<<"$(sdl2-config --cflags --libs)" || true
gcc -O2 -Wall -Wextra -o orb /src/orb.c "${SDL[@]}" -lSDL2_ttf -lSDL2_image -lGLESv2 -lm
[ -f /src/tests/np/art.jpg ] || convert -size 640x360 gradient:'#ff6a88-#3a1c71' -swirl 200 /src/tests/np/art.jpg
mkdir -p /tmp/empty /tmp/snaps
./orb --snapshot /tmp/snaps/idle.png --frames 240 --no-audio --nowplaying-dir /tmp/empty
./orb --snapshot /tmp/snaps/loud.png --frames 200 --fake-audio 1.0 --nowplaying-dir /tmp/empty
./orb --snapshot /tmp/snaps/nowplaying.png --frames 240 --fake-audio 0.6 --nowplaying-dir /src/tests/np
# idle "how to connect" panel: every source + keyboard / a subset (no keyboard) / nothing installed
PIPLAYER_NAME=PiPlayer ./orb --snapshot /tmp/snaps/idle-all.png --frames 900 --no-audio --nowplaying-dir /src/tests/np_idle
PIPLAYER_NAME="Living Room" ./orb --snapshot /tmp/snaps/idle-subset.png --frames 900 --no-audio --nowplaying-dir /src/tests/np_idle_subset
PIPLAYER_NAME=PiPlayer ./orb --snapshot /tmp/snaps/idle-none.png --frames 900 --no-audio --nowplaying-dir /src/tests/np_idle_none
# live-signal detection: no sources.json, only up-spotify.json / up-upnp.json present (+ keyboard); the only
# thing "installed" in this throwaway container is a fake browser unit, so exactly Spotify, UPnP and Browser show
mkdir -p /etc/systemd/system && touch /etc/systemd/system/piplayer-browser.service
PIPLAYER_NAME=PiPlayer ./orb --snapshot /tmp/snaps/idle-live.png --frames 900 --no-audio --nowplaying-dir /src/tests/np_idle_live
# the Wayland-overlay "press any key to return" line (offscreen stands in for the compositor here)
./orb --overlay --snapshot /tmp/snaps/overlay.png --frames 150 --fake-audio song --nowplaying-dir /tmp/empty
