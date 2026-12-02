#!/usr/bin/env bash
# PiPlayer image builder: one command; everything heavy runs in Docker (arm64 chroot).
#   build/build.sh [--config path/to/config.env]
# Reads config.env (see config.example.env). Output: out/piplayer.img (+ .sha256), log: out/build.log
# Env overrides (mostly for testing):
#   PIPLAYER_CONFIG=<file>    config path (same as --config)
#   PIPLAYER_SRC=<dir>        dir holding the component dirs           (default: repo root)
#   PIPLAYER_OUT=<file>       output image path                        (default: out/piplayer.img)
#   PIPLAYER_GROW_MB=3072     rootfs growth for the install workspace
#   PIPLAYER_SLACK_MB=384     free space left in the shrunken image (it auto-grows to the card on first boot)
#   PIPLAYER_REQUIRE_ALL=1    fail if a component dir has no install.sh (default 1)
#   PIPLAYER_NO_SHRINK=1      skip the final shrink
#   PIPLAYER_NO_BINFMT=1      on x86_64 hosts, don't auto-register qemu arm64 emulation
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"
REPO="$PP_REPO"

CONFIG_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --config) [ $# -ge 2 ] || pp_die "--config needs a path"; CONFIG_ARG="$2"; shift 2;;
    --config=*) CONFIG_ARG="${1#--config=}"; shift;;
    -h|--help) sed -n '2,13p' "${BASH_SOURCE[0]}"; exit 0;;
    *) pp_die "unknown argument: $1";;
  esac
done
CONFIG="$(pp_config_path "$CONFIG_ARG")"
[ -f "$CONFIG" ] || pp_die "config file not found: $CONFIG
  Create it:  cp config.example.env config.env  and edit it (Wi-Fi, SSH key, ...)."

[ -t 2 ] && PP_TTY=1
CACHE="$REPO/.cache"
SRC="${PIPLAYER_SRC:-$REPO}"
OUT="${PIPLAYER_OUT:-$REPO/out/piplayer.img}"
LOG="${PIPLAYER_LOG:-$(dirname "$OUT")/build.log}"
mkdir -p "$CACHE" "$(dirname "$OUT")"
OUT="$(cd "$(dirname "$OUT")" && pwd)/$(basename "$OUT")"

pp_load_config "$CONFIG"
pp_validate || { echo "Fix the problem(s) above in $CONFIG and re-run." >&2; exit 1; }

exec > >(tee -a "$LOG") 2>&1
START=$(date +%s)
echo "=== PiPlayer build $(date '+%F %T') ==="
echo "config: $CONFIG"
echo "  hostname=$PP_HOSTNAME.local  device name=\"$PP_DEVICE_NAME\"  timezone=$PP_TIMEZONE  wifi country=$PP_WIFI_COUNTRY"
if [ -n "$PP_WIFI_SSID" ]; then echo "  wifi: configured (SSID/passphrase not shown)"
else pp_warn "WIFI_SSID is empty: building WITHOUT Wi-Fi. The Pi will need Ethernet to be reachable."; fi
echo "  ssh key: $PP_SSH_PUBKEY"
if [ -n "$PP_PLAYER_PASSWORD" ]; then echo "  player password: set (console login only; SSH is key-only)"
else echo "  player password: locked (SSH key only)"; fi
[ -z "$PP_EXTRA_CA_FILE" ] || echo "  extra build-time CA: $PP_EXTRA_CA_FILE (not installed into the image)"
echo "  components: $PP_COMPONENTS"
for c in $PP_COMPONENTS; do
  [ -f "$SRC/$c/install.sh" ] || [ "${PIPLAYER_REQUIRE_ALL:-1}" != 1 ] || pp_die "$SRC/$c/install.sh missing (PIPLAYER_REQUIRE_ALL=1)"
done

for t in curl python3 xz; do command -v "$t" >/dev/null 2>&1 || pp_die "'$t' is required on the host but not found."; done
pp_check_docker
# Docker must be able to bind-mount these host paths (Docker Desktop/colima/OrbStack share $HOME by default).
case "$REPO $SRC" in *"$HOME"*) ;; *) pp_warn "repo outside \$HOME: make sure Docker is allowed to mount it.";; esac

# ---- 1. fetch + verify base image (Raspberry Pi OS Lite arm64, Trixie) -------------
LIST="$CACHE/os_list.json"
curl -fsSL https://downloads.raspberrypi.com/os_list_imagingutility_v4.json -o "$LIST"
read -r URL EXTRACT_SHA < <(python3 -I - "$LIST" <<'PY'
import json,sys
def walk(l):
    for o in l:
        if 'subitems' in o:
            yield from walk(o['subitems'])
        else:
            yield o
d=json.load(open(sys.argv[1]))
for o in walk(d['os_list']):
    u=o.get('url','')
    if o.get('name')=='Raspberry Pi OS Lite (64-bit)' and 'trixie' in u and 'lite' in u:
        print(u,o['extract_sha256']); break
else:
    sys.exit('Lite 64-bit Trixie entry not found in OS list')
PY
)
FN="$(basename "$URL")"
XZ="$CACHE/$FN"; IMG="$CACHE/${FN%.xz}"
echo "base image: $FN"
if [ ! -f "$IMG" ] || [ "$(pp_sha256 "$IMG")" != "$EXTRACT_SHA" ]; then
  if [ ! -f "$XZ" ]; then
    curl -fL ${PP_TTY:+--progress-bar} ${PP_TTY:--sS} -o "$XZ.part" "$URL"; mv "$XZ.part" "$XZ"
  fi
  # published .sha256 of the compressed file
  PUB_SHA="$(curl -fsSL "$URL.sha256" | awk '{print $1}')"
  [ "$PUB_SHA" = "$(pp_sha256 "$XZ")" ] || { rm -f "$XZ"; pp_die "xz sha256 mismatch (partial download? re-run)"; }
  xz -dc "$XZ" > "$IMG.part"; mv "$IMG.part" "$IMG"
  [ "$(pp_sha256 "$IMG")" = "$EXTRACT_SHA" ] || { rm -f "$IMG"; pp_die "extracted sha256 mismatch"; }
fi
echo "base image verified (sha256 matches the imager OS list + published .sha256)"

# ---- 2. builder image + run ---------------------------------------------------------
docker build -q -t piplayer-builder "$HERE" >/dev/null
# Config values are handed to the container as files in a private staging dir (never as
# command-line args / env), and the dir is removed when this script exits.
STAGE="$(mktemp -d "$CACHE/stage.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
pp_stage "$STAGE"
TMPOUT="$OUT.building"
rm -f "$TMPOUT"
docker run --rm --privileged --platform linux/arm64 \
  -v "$HERE:/build:ro" -v "$IMG:/base.img:ro" -v "$SRC:/src:ro" \
  -v "$STAGE:/stage:ro" \
  -v "$(dirname "$OUT"):/out" \
  -e PIPLAYER_OUT_NAME="$(basename "$TMPOUT")" \
  -e PIPLAYER_GROW_MB="${PIPLAYER_GROW_MB:-3072}" \
  -e PIPLAYER_SLACK_MB="${PIPLAYER_SLACK_MB:-384}" \
  -e PIPLAYER_REQUIRE_ALL="${PIPLAYER_REQUIRE_ALL:-1}" \
  -e PIPLAYER_NO_SHRINK="${PIPLAYER_NO_SHRINK:-0}" \
  piplayer-builder bash /build/inside.sh

mv "$TMPOUT" "$OUT"
( cd "$(dirname "$OUT")" && printf '%s  %s\n' "$(pp_sha256 "$(basename "$OUT")")" "$(basename "$OUT")" > "$(basename "$OUT").sha256" )
echo "=== DONE in $(( $(date +%s) - START ))s: $OUT ($(du -h "$OUT" | cut -f1), $(pp_size "$OUT") bytes)"
cat "$OUT.sha256"
echo "Next: build/verify-image.sh   then flash with Raspberry Pi Imager (OS: Use custom) or build/flash.sh"
