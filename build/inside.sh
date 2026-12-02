#!/usr/bin/env bash
# Runs INSIDE the privileged arm64 builder container. Not meant to be run by hand.
set -euo pipefail
set +x
W=/work; M=/mnt/root
mkdir -p "$W" "$M"
IMG="$W/piplayer.img"
SECTOR=512

LOOPS=()
cleanup() {
  set +e
  for m in dev/pts dev proc sys boot/firmware; do umount -l "$M/$m" 2>/dev/null; done
  umount -l "$M" 2>/dev/null
  for l in "${LOOPS[@]}"; do losetup -d "$l" 2>/dev/null; done
}
trap cleanup EXIT
step() { echo; echo "--- $* ($(date +%T))"; }

# loop device nodes are not auto-created in containers
for i in $(seq 0 63); do [ -e /dev/loop$i ] || mknod /dev/loop$i b 7 $i; done

step "copy + grow image (+${PIPLAYER_GROW_MB} MB)"
cp --sparse=always /base.img "$IMG"
truncate -s "+${PIPLAYER_GROW_MB}M" "$IMG"
echo ", +" | sfdisk -q --no-reread -N 2 "$IMG"
part_field() { # part_field <num> <start|size>
  sfdisk -d "$IMG" | grep -E "img$1 :" | sed -E "s/.*$2= *([0-9]+).*/\1/"
}
P1_START=$(part_field 1 start); P1_SIZE=$(part_field 1 size)
P2_START=$(part_field 2 start); P2_SIZE=$(part_field 2 size)
echo "p1 start=$P1_START size=$P1_SIZE; p2 start=$P2_START size=$P2_SIZE"
ROOTDEV=$(losetup -f --show -o $((P2_START*SECTOR)) --sizelimit $((P2_SIZE*SECTOR)) "$IMG"); LOOPS+=("$ROOTDEV")
BOOTDEV=$(losetup -f --show -o $((P1_START*SECTOR)) --sizelimit $((P1_SIZE*SECTOR)) "$IMG"); LOOPS+=("$BOOTDEV")
e2fsck -fy "$ROOTDEV" >/dev/null || true
resize2fs "$ROOTDEV"

step "mount + chroot plumbing"
mount "$ROOTDEV" "$M"
mount "$BOOTDEV" "$M/boot/firmware"
mount --bind /dev "$M/dev"; mount -t devpts devpts "$M/dev/pts"
mount -t proc proc "$M/proc"; mount -t sysfs sys "$M/sys"
RESOLV_LINK=""
if [ -L "$M/etc/resolv.conf" ]; then RESOLV_LINK=$(readlink "$M/etc/resolv.conf"); rm "$M/etc/resolv.conf"; else mv "$M/etc/resolv.conf" "$M/etc/resolv.conf.orig" 2>/dev/null || true; fi
cp /etc/resolv.conf "$M/etc/resolv.conf"
printf '#!/bin/sh\nexit 101\n' > "$M/usr/sbin/policy-rc.d"; chmod +x "$M/usr/sbin/policy-rc.d"
[ "$(chroot "$M" uname -m)" = aarch64 ] || { echo "ERROR: chroot is not arm64"; exit 1; }

step "stage configuration (values never printed)"
install -d -m 700 "$M/tmp/piplayer-build"
S="$M/tmp/piplayer-build"
for f in ssid psk country timezone hostname devname authorized_keys; do cp "/stage/$f" "$S/$f"; done
# account password: only a SHA-512 crypt hash enters the image; empty => account stays locked
if [ -s /stage/password ]; then openssl passwd -6 -stdin < /stage/password > "$S/pw.hash"; fi
grep -q '^\(ssh-\|ecdsa-\|sk-\)' "$S/authorized_keys" || { echo "ERROR: not an ssh public key"; exit 1; }
TZ_NAME=$(cat "$S/timezone")
[ -f "$M/usr/share/zoneinfo/$TZ_NAME" ] || { echo "ERROR: TIMEZONE '$TZ_NAME' does not exist in the image's zoneinfo (e.g. Etc/UTC, Europe/Berlin)"; exit 1; }
cp /build/chroot-base.sh "$S/base.sh"
cp /build/nmkeyfile.sh "$S/nmkeyfile.sh"

step "base setup in chroot"
chroot "$M" env DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8 bash /tmp/piplayer-build/base.sh

step "component installers"
for c in $(cat /stage/components); do   # validated list, in install order (see lib.sh)
  if [ -f "/src/$c/install.sh" ]; then
    echo ">> installing component: $c"
    rm -rf "$M/tmp/piplayer-src/$c"; mkdir -p "$M/tmp/piplayer-src"
    cp -a "/src/$c" "$M/tmp/piplayer-src/$c"
    CAENV=()
    if [ -s /stage/ca.pem ]; then
      cat "$M/etc/ssl/certs/ca-certificates.crt" /stage/ca.pem > "$M/tmp/piplayer-build/ca.pem"
      CA=/tmp/piplayer-build/ca.pem
      CAENV=("NODE_EXTRA_CA_CERTS=$CA" "npm_config_cafile=$CA" "PIP_CERT=$CA" "SSL_CERT_FILE=$CA" "REQUESTS_CA_BUNDLE=$CA" "CURL_CA_BUNDLE=$CA")
    fi
    if ! chroot "$M" env DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8 "${CAENV[@]}" bash -c "set -euo pipefail; cd /tmp/piplayer-src/$c && bash install.sh"; then
      echo "ERROR: component '$c' install.sh FAILED - aborting build"; exit 1
    fi
    echo ">> component $c OK"
  elif [ "${PIPLAYER_REQUIRE_ALL:-1}" = 1 ]; then
    echo "ERROR: /src/$c/install.sh missing and PIPLAYER_REQUIRE_ALL=1"; exit 1
  else
    echo "WARNING: $c/install.sh not found - component SKIPPED"
  fi
done

step "final cleanup + first-boot state"
chroot "$M" env DEBIAN_FRONTEND=noninteractive bash /tmp/piplayer-build/base.sh --finalize
rm -rf "$M/tmp/piplayer-build" "$M/tmp/piplayer-src" "$M/usr/sbin/policy-rc.d"
rm -f "$M/etc/resolv.conf"
if [ -n "$RESOLV_LINK" ]; then ln -s "$RESOLV_LINK" "$M/etc/resolv.conf"; else mv "$M/etc/resolv.conf.orig" "$M/etc/resolv.conf" 2>/dev/null || true; fi
sync
for m in dev/pts dev proc sys boot/firmware; do umount "$M/$m"; done
fsck.vfat -n "$BOOTDEV" || true
umount "$M"
e2fsck -fy "$ROOTDEV" || { rc=$?; [ $rc -le 1 ] || { echo "ERROR: e2fsck rc=$rc"; exit 1; }; }

FINAL_SECTORS=$((P2_SIZE + 0))
if [ "${PIPLAYER_NO_SHRINK:-0}" != 1 ]; then
  step "shrink filesystem + partition + image (first boot regrows to the card)"
  BS=$(dumpe2fs -h "$ROOTDEV" 2>/dev/null | awk '/^Block size:/{print $3}')
  MINB=$(resize2fs -P "$ROOTDEV" 2>/dev/null | awk '/minimum size/{print $NF}')
  NEWB=$(( MINB + PIPLAYER_SLACK_MB*1024*1024/BS ))
  resize2fs "$ROOTDEV" "$NEWB"
  e2fsck -fy "$ROOTDEV" >/dev/null || { rc=$?; [ $rc -le 1 ] || exit 1; }
  FINAL_SECTORS=$(( (NEWB*BS + SECTOR-1)/SECTOR ))
  FINAL_SECTORS=$(( (FINAL_SECTORS + 2047)/2048*2048 ))   # 1 MiB align
  losetup -d "$ROOTDEV"; losetup -d "$BOOTDEV"; LOOPS=()
  echo ",${FINAL_SECTORS}" | sfdisk -q --no-reread -N 2 "$IMG"
  truncate -s $(( (P2_START + FINAL_SECTORS)*SECTOR )) "$IMG"
  # re-verify through a fresh loop
  L=$(losetup -f --show -o $((P2_START*SECTOR)) "$IMG"); LOOPS+=("$L")
  e2fsck -fn "$L"
  losetup -d "$L"; LOOPS=()
fi

step "write output"
cp "$IMG" "/out/$PIPLAYER_OUT_NAME"
ls -l "/out/$PIPLAYER_OUT_NAME" | awk '{print "image bytes:", $5}'
