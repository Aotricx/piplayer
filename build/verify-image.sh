#!/usr/bin/env bash
# Inspect a built image read-only in a container and check it matches your config:
#   build/verify-image.sh [--config file] [image]      (default image: out/piplayer.img)
# Prints PASS/FAIL per check. No secrets are printed (only presence/permissions).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"
CONFIG_ARG=""; IMG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --config) CONFIG_ARG="${2:?--config needs a path}"; shift 2;;
    *) IMG="$1"; shift;;
  esac
done
IMG="${IMG:-$PP_REPO/out/piplayer.img}"
[ -f "$IMG" ] || pp_die "no image: $IMG (run build/build.sh first)"
IMG="$(cd "$(dirname "$IMG")" && pwd)/$(basename "$IMG")"
CONFIG="$(pp_config_path "$CONFIG_ARG")"
[ -f "$CONFIG" ] || pp_die "config file not found: $CONFIG (verify checks the image against it)"
pp_load_config "$CONFIG"; pp_validate
pp_check_docker
mkdir -p "$PP_REPO/.cache"
STAGE="$(mktemp -d "$PP_REPO/.cache/stage.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
pp_stage "$STAGE"
docker build -q -t piplayer-builder "$HERE" >/dev/null
docker run --rm --privileged --platform linux/arm64 -v "$IMG:/img:ro" -v "$HERE:/build:ro" \
  -v "$STAGE:/stage:ro" \
  piplayer-builder bash /build/verify-inside.sh
