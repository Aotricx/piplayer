#!/usr/bin/env bash
# Regenerates every image in docs/media from the real renderer (orb/orb.c), run headless
# (SDL offscreen + Mesa llvmpipe) in a debian:trixie container, then encodes with host ffmpeg.
#
#   docs/media/render.sh            # stills + display.png + animation
#   docs/media/render.sh stills     # PNG stills + display.png only
#   docs/media/render.sh anim       # orb.webp + orb.mp4 only
#
# Needs: docker (macOS: `colima start --arch aarch64 --vm-type vz`), and for the animation an
# ffmpeg with libx264 + libwebp. The orb itself is built with -Wall -Wextra -Werror.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
WHAT="${1:-all}"
FPS=30             # render frame rate (deterministic: sim time advances exactly 1/FPS per frame)
LOOP=8             # seconds in the final loop (4 bars @ 120 BPM, matches the scripted fake audio)
XFADE=2            # extra seconds rendered and cross-faded into the loop start for a seamless loop
RW=1920 RH=1200    # animation render size (downscaled for the web encodes, so detail stays crisp)
WORK="$(mktemp -d "$HERE/.work.XXXXXX")"   # inside the repo: colima only shares /Users into the VM
[ -n "${KEEP_WORK:-}" ] || trap 'rm -rf "$WORK"' EXIT   # KEEP_WORK=1 keeps frames for re-encoding

if ! docker info >/dev/null 2>&1 && [ -S "$HOME/.colima/default/docker.sock" ]; then
  export DOCKER_HOST="unix://$HOME/.colima/default/docker.sock"
fi

docker build -q -t piplayer-orb-media - >/dev/null <<'DOCKERFILE'
FROM debian:trixie
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    build-essential pkg-config libsdl2-dev libsdl2-ttf-dev libsdl2-image-dev libgles-dev libegl-dev \
    libgl1-mesa-dri libegl1 libgles2 libgbm1 fonts-inter fonts-dejavu-core fonts-droid-fallback \
    imagemagick python3 iproute2 && rm -rf /var/lib/apt/lists/*
DOCKERFILE

mkdir -p "$WORK/out"
# --hostname + --network none (with a dummy address added inside): the idle screen prints the device's
# host name and IP, so give it generic ones instead of a container id and a Docker bridge address.
docker run --rm -i --hostname piplayer --network none --cap-add NET_ADMIN -e WHAT="$WHAT" -e FPS=$FPS -e SECS=$((LOOP + XFADE)) -e RW=$RW -e RH=$RH \
  -v "$REPO:/src" -v "$WORK/out:/out" piplayer-orb-media bash -s <<'INNER'
set -euo pipefail
cd /tmp || exit 1
read -rd "" -a SDL <<<"$(sdl2-config --cflags --libs)" || true
gcc -O2 -Wall -Wextra -Werror -o orb /src/orb/orb.c "${SDL[@]}" \
    -lSDL2_ttf -lSDL2_image -lGLESv2 -lm
M=/src/docs/media
mkdir -p /out/raw /tmp/empty

if [ "$WHAT" != anim ]; then
  # made-up abstract album art: sunset over layered waves
  ARGS=$(python3 - <<'PY'
import math
d = []
for k, (y0, amp, col) in enumerate([(430, 26, "#5b2a86"), (480, 22, "#3b2074"), (535, 18, "#25185c"), (590, 14, "#150f3d")]):
    pts = [(0, 640)] + [(x, y0 + amp * math.sin(x / 640 * (3 + k) * math.pi + k * 1.3)) for x in range(0, 661, 20)] + [(640, 640)]
    d.append("-fill '%s' -draw 'polygon %s'" % (col, " ".join("%d,%d" % p for p in pts)))
print(" ".join(d))
PY
)
  eval convert -size 640x640 "gradient:'#1b1050-#ff8a5c'" \
      "\\( -size 640x640 xc:none -fill '#ffd9a8' -draw 'circle 320,360 320,200' -blur 0x14 \\)" -compose screen -composite \
      -compose over -fill "'#ffe9c8'" -draw "'circle 320,360 320,235'" $ARGS \
      -attenuate 0.2 +noise Gaussian -quality 92 $M/src/np/art.jpg
  ./orb --snapshot /out/now-playing.png --frames 420 --fake-audio 0.65 --nowplaying-dir $M/src/np
  # 295 frames: just under the 5 s at which the idle panel starts to fade in
  ./orb --snapshot /out/loud.png        --frames 295 --fake-audio 1.0  --nowplaying-dir /tmp/empty
  # the idle "how to connect" panel with every option: sources.json stands in for the installed
  # units, Spotify and UPnP come from their live up-<source>.json markers, input.json says a keyboard
  # is plugged in (so the browser is offered)
  ip link add eth0 type dummy 2>/dev/null || ip link add eth0 type veth peer name veth0
  ip addr add 192.168.1.42/24 dev eth0
  ip link set eth0 up
  PIPLAYER_NAME=PiPlayer ./orb --snapshot /out/idle.png --frames 900 --no-audio --nowplaying-dir $M/src/np_idle
  for n in now-playing loud idle; do
    convert /out/$n.png -filter Lanczos -resize 1200x -strip -define png:compression-level=9 $M/$n.png
  done
  # stylised generic monitor (no real-product design) around the still, soft shadow on a dark backdrop
  convert -size 1500x1060 radial-gradient:'#1a1d27-#07080b' \
    \( -size 1500x1060 xc:none -fill black -draw 'ellipse 750,1018 540,26 0,360' -blur 0x26 \) -composite \
    \( -size 1500x1060 xc:none -fill '#0b0c10' -draw 'roundrectangle 470,982 1030,1010 12,12' \) -composite \
    \( -size 1500x1060 xc:none -fill '#15171d' -draw 'polygon 665,900 835,900 880,986 620,986' \) -composite \
    \( -size 1500x1060 xc:none -fill '#1c1f26' -stroke '#2d313b' -strokewidth 2 -draw 'roundrectangle 100,70 1400,912 22,22' \) -composite \
    \( -size 1500x1060 xc:none -fill '#2a2e38' -draw 'roundrectangle 725,890 775,895 2,2' \) -composite \
    -fill black -draw 'roundrectangle 124,94 1376,836 8,8' \
    \( $M/now-playing.png -resize 1248x780! \) -geometry +126+96 -composite \
    \( -size 1248x780 xc:none -fill none -stroke '#ffffff14' -strokewidth 2 -draw 'roundrectangle 1,1 1246,778 4,4' \) -geometry +126+96 -composite \
    -resize 1200x -strip -define png:compression-level=9 $M/display.png
fi

if [ "$WHAT" != stills ]; then
  PIPLAYER_NAME=PiPlayer ./orb --record /out/raw --fps "$FPS" --seconds "$SECS" \
      --windowed "${RW}x${RH}" --nowplaying-dir $M/src/np
fi
INNER

if [ "$WHAT" != anim ]; then
  for f in now-playing loud idle display; do ls "$HERE/$f.png" >/dev/null; done
fi
if [ "$WHAT" = stills ]; then exit 0; fi

command -v ffmpeg >/dev/null || { echo "ffmpeg not found (brew install ffmpeg)"; exit 1; }
N=$((LOOP * FPS)); X=$((XFADE * FPS))
# Seamless loop: the last XFADE seconds of the render are blended over the first XFADE seconds,
# so output frame i<X is mix(frame N+i, frame i), continuing straight on from frame N-1.
mkdir -p "$WORK/loop"
ffmpeg -v error -y -framerate $FPS -i "$WORK/out/raw/frame_%05d.png" -filter_complex "
  [0]split=3[a][b][c];
  [a]trim=start_frame=$N,setpts=PTS-STARTPTS[tail];
  [b]trim=end_frame=$X,setpts=PTS-STARTPTS[head];
  [c]trim=start_frame=$X:end_frame=$N,setpts=PTS-STARTPTS[mid];
  [tail][head]blend=all_expr='A*(1-T/$XFADE)+B*(T/$XFADE)'[fade];
  [fade][mid]concat=n=2:v=1[o]" -map '[o]' -start_number 0 "$WORK/loop/%05d.png"

encode() {  # encode "$WORK/loop" -> orb.webp (README hero) + orb.mp4 (full quality)
  local L="$1"
  # Animated WebP: 1200 px, 24 fps, high quality. GitHub renders it inline and it loops.
  ffmpeg -v error -y -framerate $FPS -i "$L/%05d.png" -vf "fps=24,scale=1200:-2:flags=lanczos" \
    -c:v libwebp_anim -quality ${WEBP_Q:-88} -compression_level 6 -preset picture -loop 0 -an "$HERE/orb.webp"
  # MP4: 1920 px, 30 fps, visually lossless (the gas gradients band badly at low bitrates).
  ffmpeg -v error -y -framerate $FPS -i "$L/%05d.png" -c:v libx264 -preset slower -crf 14 -tune grain \
    -pix_fmt yuv420p -movflags +faststart -an "$HERE/orb.mp4"
}
encode "$WORK/loop"
rm -f "$HERE/orb.gif"
ls -l "$HERE"/*.png "$HERE"/orb.*
