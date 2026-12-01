#!/usr/bin/env bash
# Write the image to an SD card from the terminal (macOS or Linux):
#   build/flash.sh [--device /dev/diskN|/dev/sdX] [image]      (default image: out/piplayer.img)
# The universal, friendlier alternative on ANY OS is Raspberry Pi Imager:
#   Choose Device: Raspberry Pi 5 -> Choose OS: "Use custom" -> out/piplayer.img -> pick the card.
#   Say NO / SKIP to OS customisation: everything is already baked into the image.
# Safety: only removable/external physical disks are accepted (never the boot disk),
# between the image size and PIPLAYER_FLASH_MAX_GB (default 256) GB. You must retype the device name.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"
DEVICE=""; IMG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --device) DEVICE="${2:?--device needs a path}"; shift 2;;
    -h|--help) sed -n '2,9p' "${BASH_SOURCE[0]}"; exit 0;;
    *) IMG="$1"; shift;;
  esac
done
IMG="${IMG:-$PP_REPO/out/piplayer.img}"
MAX=$(( ${PIPLAYER_FLASH_MAX_GB:-256} * 1000000000 ))
OS="$(uname -s)"

imager_help() {
cat <<EOT

--------------------------------------------------------------------------
Use the graphical Raspberry Pi Imager instead (works on every OS):
  1. Choose Device: Raspberry Pi 5.  Choose OS: "Use custom" -> pick
        $IMG
  2. Choose Storage: your SD card.
  3. When asked about OS customisation choose NO / SKIP: Wi-Fi, SSH, user and
     hostname are already baked into the image.
  4. Write, then eject and put the card in the Pi.
  Expected checksum:  $(cut -d' ' -f1 "$IMG.sha256" 2>/dev/null || echo "see $IMG.sha256")
(On macOS a raw-device write from the terminal is refused unless the terminal has
 Full Disk Access / Removable Volumes permission in System Settings > Privacy & Security.)
--------------------------------------------------------------------------
EOT
}

case "$OS" in Darwin|Linux) ;; *) echo "build/flash.sh supports macOS and Linux only ($OS)."; imager_help; exit 1;; esac
[ -f "$IMG" ] || pp_die "image not found: $IMG (run build/build.sh)"
IMG_BYTES=$(pp_size "$IMG")
if [ -f "$IMG.sha256" ]; then
  echo "Checking image checksum..."
  [ "$(cut -d' ' -f1 "$IMG.sha256")" = "$(pp_sha256 "$IMG")" ] || pp_die "image checksum mismatch - rebuild."
fi

# ---- pick the target disk ---------------------------------------------------------------
if [ "$OS" = Darwin ]; then
  disk_ok() { # disk_ok /dev/diskN -> 0 if external, removable-ish, right size
    local info size loc rem proto
    info=$(diskutil info "$1") || return 1
    size=$(printf '%s\n' "$info" | sed -n 's/.*Disk Size:.*(\([0-9]*\) Bytes).*/\1/p' | head -1)
    loc=$(printf '%s\n' "$info" | awk -F: '/Device Location/{gsub(/ /,"",$2);print $2}')
    rem=$(printf '%s\n' "$info" | awk -F: '/Removable Media/{gsub(/^ +/,"",$2);print $2}')
    proto=$(printf '%s\n' "$info" | awk -F: '/Protocol/{gsub(/^ +/,"",$2);print $2}')
    [ "$loc" = External ] || return 1
    [ -n "$size" ] && [ "$size" -gt "$IMG_BYTES" ] && [ "$size" -le "$MAX" ] || return 1
    case "$rem" in Removable*|Yes*) return 0;; esac
    [ "$proto" = "Secure Digital" ]
  }
  list_all() { diskutil list external physical || true; }
  candidates() { for d in $(diskutil list external physical | awk '/^\/dev\/disk[0-9]+/{print $1}'); do disk_ok "$d" && echo "$d"; done; }
else
  ROOT_DISK=$(lsblk -no PKNAME "$(findmnt -no SOURCE /)" 2>/dev/null | head -1 || true)
  disk_ok() { # disk_ok /dev/sdX
    local n="${1#/dev/}" line size type rm hp
    [ "$n" != "$ROOT_DISK" ] || return 1
    line=$(lsblk -dbnpo NAME,SIZE,TYPE,RM,HOTPLUG "$1" 2>/dev/null) || return 1
    read -r _ size type rm hp <<<"$line"
    [ "$type" = disk ] || return 1
    [ "$size" -gt "$IMG_BYTES" ] && [ "$size" -le "$MAX" ] || return 1
    [ "$rm" = 1 ] || [ "$hp" = 1 ]
  }
  list_all() { lsblk -dpo NAME,SIZE,MODEL,TRAN,RM,HOTPLUG,TYPE || true; }
  candidates() { for d in $(lsblk -dpno NAME,TYPE | awk '$2=="disk"{print $1}'); do disk_ok "$d" && echo "$d"; done; }
fi

if [ -n "$DEVICE" ]; then
  disk_ok "$DEVICE" || { echo "$DEVICE is not an acceptable target (must be a removable/external disk larger than the image, not the boot disk)."; list_all; exit 1; }
  DISK="$DEVICE"
else
  mapfile -t CANDS < <(candidates)
  if [ ${#CANDS[@]} -ne 1 ]; then
    echo "Expected exactly one SD-card-like disk (removable/external); found ${#CANDS[@]}. Plug in just the card, or pass --device."
    echo "Current disks:"; list_all
    imager_help; exit 1
  fi
  DISK="${CANDS[0]}"
fi

echo
echo "About to ERASE AND OVERWRITE:"
if [ "$OS" = Darwin ]; then
  diskutil info "$DISK" | grep -E 'Device Node|Device / Media Name|Disk Size|Protocol|Removable Media|Device Location'
  diskutil list "$DISK"
else
  lsblk -po NAME,SIZE,MODEL,TRAN,MOUNTPOINTS "$DISK"
fi
echo "with: $IMG ($(du -h "$IMG" | cut -f1))"
printf 'Type the device name (%s) to confirm: ' "${DISK#/dev/}"
read -r ans
[ "$ans" = "${DISK#/dev/}" ] || { echo "aborted."; exit 1; }

# ---- write -------------------------------------------------------------------------------
echo "Writing (sudo will ask for your password)..."
sudo -v
if [ "$OS" = Darwin ]; then
  diskutil unmountDisk "$DISK"
  RAW="/dev/r${DISK#/dev/}"
  ERR=$(mktemp)
  set +e
  ( sudo dd if="$IMG" of="$RAW" bs=4m 2> "$ERR" & DDPID=$!
    # macOS dd prints progress on SIGINFO
    while kill -0 $DDPID 2>/dev/null; do sleep 5; sudo kill -INFO $DDPID 2>/dev/null; tail -n1 "$ERR" | tr '\r' '\n' | tail -n1; done
    wait $DDPID ); rc=$?
  set -e
  if grep -qiE 'permission denied|not permitted|Resource busy' "$ERR" || [ $rc -ne 0 ]; then
    echo "dd failed: $(tail -n3 "$ERR")"; rm -f "$ERR"; imager_help; exit 1
  fi
  rm -f "$ERR"
  BS=4194304
else
  for p in $(lsblk -lnpo NAME,MOUNTPOINTS "$DISK" | awk 'NF>1{print $1}'); do sudo umount "$p" || true; done
  RAW="$DISK"
  sudo dd if="$IMG" of="$RAW" bs=4M conv=fsync status=progress || { imager_help; exit 1; }
  BS=4194304
fi
sync
echo "Verifying (reading back $IMG_BYTES bytes and hashing)..."
WANT=$(pp_sha256 "$IMG")
GOT=$(sudo dd if="$RAW" bs=$BS count=$(( (IMG_BYTES + BS - 1) / BS )) 2>/dev/null | head -c "$IMG_BYTES" | { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi; } | cut -d' ' -f1)
if [ "$WANT" != "$GOT" ]; then echo "VERIFY FAILED (card does not match image). Try again, another card, or Raspberry Pi Imager."; imager_help; exit 1; fi
echo "Verify OK."
if [ "$OS" = Darwin ]; then diskutil eject "$DISK" || true; else sudo eject "$DISK" 2>/dev/null || true; fi
echo "Done. Insert the card in the Pi and power on; first boot expands the filesystem, give it ~1-2 minutes."
