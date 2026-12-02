#!/usr/bin/env bash
set -uo pipefail
for i in $(seq 0 63); do [ -e /dev/loop$i ] || mknod /dev/loop$i b 7 $i; done
get() { sfdisk -d /img | grep -E "img$1 :" | sed -E "s/.*$2= *([0-9]+).*/\1/"; }
R=$(losetup -r -f --show -o $(( $(get 2 start)*512 )) /img)
B=$(losetup -r -f --show -o $(( $(get 1 start)*512 )) --sizelimit $(( $(get 1 size)*512 )) /img)
M=/mnt/v; mkdir -p $M
trap 'umount -l $M/boot/firmware $M 2>/dev/null; losetup -d $R $B 2>/dev/null' EXIT
mount -o ro,noload $R $M; mount -o ro $B $M/boot/firmware
FAIL=0
# expected values (from the user's config) staged by verify-image.sh; never echoed
EXP_HOST=$(cat /stage/hostname); EXP_TZ=$(cat /stage/timezone); EXP_CC=$(cat /stage/country); EXP_NAME=$(cat /stage/devname)
. /build/nmkeyfile.sh
ok()   { echo "PASS  $*"; }
bad()  { echo "FAIL  $*"; FAIL=1; }
chk()  { local d="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
sh()   { chroot $M "$@"; }
has()  { case " $(cat /stage/components) " in *" $1 "*) return 0;; esac; return 1; }
mount -t tmpfs tmpfs $M/tmp; mount -t tmpfs tmpfs $M/run; mount -t proc proc $M/proc; mount --bind /dev $M/dev
trap 'umount -l $M/tmp $M/run $M/proc $M/dev 2>/dev/null; umount -l $M/boot/firmware $M 2>/dev/null; losetup -d $R $B 2>/dev/null' EXIT
cd $M || exit 1

echo "== partition table / fs"; sfdisk -d /img | grep -E 'img[12] :'; e2fsck -fn $R 2>&1 | tail -1
echo "== user"
echo "passwd: $(grep '^player:' etc/passwd | cut -d: -f1,3,4,6,7)"
if [ -s /stage/password ]; then
  chk "player password hash set (sha512)" bash -c 'awk -F: '"'"'$1=="player"{exit !($2 ~ /^\$6\$/)}'"'"' etc/shadow'
else
  chk "player password locked (no PLAYER_PASSWORD)" bash -c 'awk -F: '"'"'$1=="player"{exit !($2 ~ /^[!*]/)}'"'"' etc/shadow'
fi
echo "root locked: $(awk -F: '$1=="root"{print $2}' etc/shadow | cut -c1)"
echo "groups: $(sh id player)"
chk "no leftover pi user/group" bash -c '! grep -qE "^pi:" etc/passwd etc/group'
chk "uid/gid 1000 == player" bash -c '[ "$(chroot . id -u player)" = 1000 ] && [ "$(chroot . id -g player)" = 1000 ]'
for g in audio video render input bluetooth sudo; do chk "player in $g" bash -c "chroot . id -nG player | tr ' ' '\n' | grep -qx $g"; done
chk "sudoers NOPASSWD valid" bash -c 'grep -q "player ALL=(ALL) NOPASSWD:ALL" etc/sudoers.d/010_player-nopasswd && stat -c %a etc/sudoers.d/010_player-nopasswd | grep -q 440'
chk "linger file" test -e var/lib/systemd/linger/player
echo "== ssh"
chk "sshd_config.d key-only" bash -c 'grep -q "^PasswordAuthentication no" etc/ssh/sshd_config.d/00-piplayer.conf'
mkdir -p $M/run/sshd; sh ssh-keygen -q -t ed25519 -N '' -f /tmp/k
SSHD=$(sh /usr/sbin/sshd -T -h /tmp/k -C user=player,host=x,addr=1.2.3.4 2>&1)
if echo "$SSHD" | grep -qx "passwordauthentication no" && echo "$SSHD" | grep -qx "kbdinteractiveauthentication no" && echo "$SSHD" | grep -qx "permitrootlogin no"; then ok "sshd -T effective: password/kbd-interactive/root login all off"; else bad "sshd -T effective"; echo "$SSHD" | head -3; fi
sh /usr/sbin/sshd -T -h /tmp/k -C user=player,host=x,addr=1.2.3.4 2>&1 | grep -E '^(passwordauthentication|kbdinteractiveauthentication|permitrootlogin|pubkeyauthentication|banner|authorizedkeysfile) '
chk "authorized_keys == configured SSH_PUBKEY" cmp home/player/.ssh/authorized_keys /stage/authorized_keys
echo "perms: ssh dir $(stat -c '%a %u' home/player/.ssh) keys $(stat -c '%a %u' home/player/.ssh/authorized_keys)"
chk "ssh.service enabled" test -L etc/systemd/system/multi-user.target.wants/ssh.service
chk "no baked host keys" bash -c '! ls etc/ssh/ssh_host_* 2>/dev/null'
chk "regenerate_ssh_host_keys enabled" test -L etc/systemd/system/sysinit.target.wants/regenerate_ssh_host_keys.service
echo "== network"
F=etc/NetworkManager/system-connections/piplayer-wifi.nmconnection
if [ -s /stage/ssid ]; then
  echo "wifi keyfile: $(stat -c '%a %U:%G' $F)  keys: $(grep -oE '^(id|type|key-mgmt|autoconnect)=[^ ]*' $F | tr '\n' ' ')"
  chk "keyfile mode 600 root" bash -c "[ \"\$(stat -c '%a %U' $F)\" = '600 root' ]"
  chk "keyfile has ssid+psk (non-empty)" bash -c "grep -qE '^ssid=.+' $F && grep -qE '^psk=.{8,}' $F"
  chk "keyfile ssid == WIFI_SSID" grep -qxF "ssid=$(nm_ssid_bytes < /stage/ssid)" $F
  chk "keyfile psk == WIFI_PSK" grep -qxF "psk=$(nm_escape_str < /stage/psk)" $F
else
  chk "no Wi-Fi profile (WIFI_SSID empty)" bash -c "! test -e $F"
fi
echo "hostname: $(cat etc/hostname); hosts: $(grep 127.0.1.1 etc/hosts)"
chk "hostname == HOSTNAME" bash -c '[ "$(cat etc/hostname)" = "$1" ] && grep -qE "^127.0.1.1[[:space:]]+$1\$" etc/hosts' _ "$EXP_HOST"
chk "timezone == TIMEZONE" bash -c '[ "$(cat etc/timezone)" = "$1" ] && [ "$(readlink etc/localtime)" = "/usr/share/zoneinfo/$1" ]' _ "$EXP_TZ"
chk "avahi + NM enabled" bash -c 'test -L etc/systemd/system/multi-user.target.wants/avahi-daemon.service && test -L etc/systemd/system/multi-user.target.wants/NetworkManager.service'
echo "rfkill modprobe: $(cat etc/modprobe.d/rfkill_default.conf | tail -1)"
echo "== boot files"
echo "cmdline: $(cat boot/firmware/cmdline.txt)"
chk "cmdline single line, has resize+quiet+regdom+root" bash -c '[ "$(wc -l < boot/firmware/cmdline.txt)" = 1 ] && grep -q " resize" boot/firmware/cmdline.txt && grep -q " quiet" boot/firmware/cmdline.txt && grep -q "root=PARTUUID=" boot/firmware/cmdline.txt'
echo "config.txt (active lines):"; grep -vE '^\s*(#|$)' boot/firmware/config.txt | sed 's/^/   /'
chk "vc4-kms-v3d kept" grep -q '^dtoverlay=vc4-kms-v3d' boot/firmware/config.txt
chk "no forced hdmi mode" bash -c '! grep -qE "^\s*(hdmi_group|hdmi_mode|hdmi_force_hotplug|hdmi_cvt|hdmi_timings)" boot/firmware/config.txt'
chk "disable_splash=1" grep -q '^disable_splash=1' boot/firmware/config.txt
chk "kernel+initramfs on boot part" bash -c 'ls boot/firmware/kernel_2712.img boot/firmware/initramfs_2712 boot/firmware/bcm2712-rpi-5-b.dtb'
chk "initramfs has resize_early + parted (rootfs auto-expand)" bash -c 'lsinitramfs boot/firmware/initramfs_2712 > /tmp/ils; grep -q local-premount/resize_early /tmp/ils && grep -q bin/parted /tmp/ils'
echo "== first boot"
echo "machine-id: [$(cat etc/machine-id)]"; chk "machine-id uninitialized (first-boot)" bash -c '[ "$(cat etc/machine-id)" = uninitialized ]'
chk "cloud-init disabled flag" test -f etc/cloud/cloud-init.disabled
chk "userconfig masked" bash -c '[ "$(readlink etc/systemd/system/userconfig.service)" = /dev/null ]'
chk "systemd-firstboot masked" bash -c '[ "$(readlink etc/systemd/system/systemd-firstboot.service)" = /dev/null ]'
chk "rpi-resize enabled (grows root fs)" test -L etc/systemd/system/sysinit.target.wants/rpi-resize.service
chk "no boot-partition userconf/ssh trigger files" bash -c '! ls boot/firmware/userconf* boot/firmware/ssh boot/firmware/ssh.txt 2>/dev/null'
echo "== fstab/journald/watchdog/env"
grep -E 'ext4|vfat' etc/fstab
chk "root noatime" grep -qE '\s/\s+ext4\s+\S*noatime' etc/fstab
echo "journald: $(grep -v '^\[' etc/systemd/journald.conf.d/50-piplayer.conf | tr '\n' ' ')"; echo "watchdog: $(grep -v '^\[' etc/systemd/system.conf.d/50-piplayer-watchdog.conf | grep -v '^#' | tr '\n' ' ')"
chk "persistent journal dir absent" bash -c '! test -d var/log/journal'
echo "piplayer.env: $(cat etc/piplayer/piplayer.env)"
chk "cmdline regdom == WIFI_COUNTRY" grep -qE " cfg80211\.ieee80211_regdom=$EXP_CC( |\$)" boot/firmware/cmdline.txt
chk "piplayer.env PIPLAYER_NAME == DEVICE_NAME" grep -qxF "PIPLAYER_NAME=\"$EXP_NAME\"" etc/piplayer/piplayer.env
echo "== enabled units"
echo "system wants:"; for d in etc/systemd/system/*.wants; do for f in $d/*; do [ -e "$f" ] || [ -L "$f" ] && echo "  $(basename $d)/$(basename $f)"; done; done | grep -E 'piplayer|ssh|avahi|Network|bluetooth|regenerate|rpi-resize|cloud|userconfig|apt|wpa'
echo "masked: $(find etc/systemd/system -maxdepth 1 -lname /dev/null -printf '%f ')"
echo "global user wants:"; ls etc/systemd/user/*.wants 2>/dev/null | sed 's/^/  /'
chk "units: orb enabled" test -L etc/systemd/system/multi-user.target.wants/piplayer-orb.service
chk "units: AirPlay enabled" test -L etc/systemd/user/default.target.wants/piplayer-shairport.service
echo "components: $(cat /stage/components)"
for c in cast browser connect; do
  has $c || chk "$c: left out of COMPONENTS, so not installed" bash -c "! test -e opt/piplayer/$c"
done
if has cast; then
  chk "cast: unit enabled" test -L etc/systemd/user/default.target.wants/piplayer-cast.service
fi
if has connect; then
  echo "== connect (Spotify Connect + UPnP)"
  chk "connect: go-librespot pinned binary installed + executable" bash -c 'test -x opt/piplayer/connect/go-librespot && grep -q "^v[0-9]" opt/piplayer/connect/go-librespot.version'
  chk "connect: gmediarender installed" test -x usr/bin/gmediarender
  chk "connect: scripts installed + parse" bash -c '(cd opt/piplayer/connect && test -x piplayer-spotify && test -x piplayer-upnp && bash -n piplayer-spotify && bash -n piplayer-upnp) && chroot . python3 -c "import sys; [compile(open(\"/opt/piplayer/connect/\" + f).read(), f, \"exec\") for f in sys.argv[1:]]" spotify_meta.py upnp_meta.py exclusive.py connect_np.py upnp_client.py'
  chk "connect: 5 user units enabled globally" bash -c 'for u in piplayer-spotify piplayer-spotify-meta piplayer-upnp piplayer-upnp-meta piplayer-exclusive; do test -L etc/systemd/user/default.target.wants/$u.service || exit 1; done'
  chk "connect: distro gmediarender service masked (exactly one renderer: ours)" bash -c '[ "$(readlink etc/systemd/system/gmediarender.service)" = /dev/null ]'
  chk "connect: upnp unit stops with SIGINT (gmediarender ignores SIGTERM)" grep -q '^KillSignal=SIGINT' etc/systemd/user/piplayer-upnp.service
  chk "connect: gstreamer pulsesink + libav + python websockets present" bash -c 'ls usr/lib/*/gstreamer-1.0/libgstpulseaudio.so usr/lib/*/gstreamer-1.0/libgstlibav.so >/dev/null && chroot . python3 -c "import websockets.sync.client"'
fi
if has browser; then
  echo "== browser mode"
  chk "browser: scripts installed + executable" bash -c 'for f in piplayer-browser-session piplayer-browser-stop piplayer-session-apps piplayer-orb-overlay piplayer-mode piplayer-input piplayer-mpris-bridge piplayer-orb-host; do test -x opt/piplayer/browser/bin/$f || exit 1; done'
  chk "browser: bash scripts parse" bash -c 'for f in piplayer-browser-session piplayer-browser-stop piplayer-session-apps piplayer-orb-overlay piplayer-mode; do bash -n opt/piplayer/browser/bin/$f || exit 1; done'
  chk "browser: python scripts compile" bash -c 'for f in piplayer-input piplayer-mpris-bridge piplayer-orb-host; do chroot . python3 -c "import sys; compile(open(sys.argv[1]).read(), sys.argv[1], \"exec\")" /opt/piplayer/browser/bin/$f || exit 1; done'
  chk "browser: chromium, labwc, swayidle, wayland-info, wlrctl, wtype installed" bash -c 'for b in chromium labwc swayidle wayland-info wlrctl wtype; do test -x usr/bin/$b || exit 1; done'
  chk "browser: chromium sandbox helper installed setuid" test -u usr/lib/chromium/chrome-sandbox
  chk "browser: unit closes chromium cleanly on stop (keeps the sign-in)" grep -q '^ExecStop=/opt/piplayer/browser/bin/piplayer-browser-stop' etc/systemd/system/piplayer-browser.service
  chk "browser: python3-evdev, dbus, gi importable" chroot . python3 -c "import evdev, dbus, gi"
  chk "browser: SDL2 can load Wayland (libwayland-egl, libxkbcommon)" bash -c 'chroot . ldconfig -p | grep -q libwayland-egl && chroot . ldconfig -p | grep -q libxkbcommon'
  chk "browser: orb binary installed" test -x opt/piplayer/orb/piplayer-orb
  chk "browser: chromium policy is valid JSON" jq -e . etc/chromium/policies/managed/piplayer.json
  chk "browser: Orb button extension installed (manifest, scripts, icons)" bash -c 'cd opt/piplayer/browser/extension && jq -e ".manifest_version==3 and (.key|length>100)" manifest.json >/dev/null && test -s background.js && test -s content.js && test -s icons/16.png && test -s icons/128.png'
  chk "browser: native messaging host manifest for the extension's fixed ID" bash -c 'jq -e ".name==\"com.piplayer.orb\" and .path==\"/opt/piplayer/browser/bin/piplayer-orb-host\" and (.allowed_origins==[\"chrome-extension://kckafbaeffkpobofheokajphiaplkfof/\"])" etc/chromium/native-messaging-hosts/com.piplayer.orb.json'
  chk "browser: policy pins the extension to the toolbar" jq -e '.ExtensionSettings["kckafbaeffkpobofheokajphiaplkfof"].toolbar_pin=="force_pinned"' etc/chromium/policies/managed/piplayer.json
  chk "browser: session loads the extension (--load-extension)" grep -q -- '--load-extension=/opt/piplayer/browser/extension' opt/piplayer/browser/bin/piplayer-session-apps
  chk "browser: overlay script has show" grep -q 'show)' opt/piplayer/browser/bin/piplayer-orb-overlay
  chk "browser: labwc config is well-formed XML" bash -c 'for f in rc.xml menu.xml; do chroot . python3 -c "import sys,xml.etree.ElementTree as E; E.parse(sys.argv[1])" /opt/piplayer/browser/labwc/$f || exit 1; done'
  chk "browser: labwc keybinds F9 / C-F9 / C-A-BackSpace present" bash -c 'grep -q "key=\"F9\"" opt/piplayer/browser/labwc/rc.xml && grep -q "key=\"C-F9\"" opt/piplayer/browser/labwc/rc.xml && grep -q "C-A-BackSpace" opt/piplayer/browser/labwc/rc.xml'
  chk "browser: seatd installed + enabled (compositor gets GPU/input through it)" bash -c 'test -x usr/sbin/seatd -o -x usr/bin/seatd && test -L etc/systemd/system/multi-user.target.wants/seatd.service'
  chk "browser: sudoers drop-in valid" bash -c 'chroot . visudo -cf /etc/sudoers.d/020_piplayer-browser'
  chk "browser: input listener enabled at boot" test -L etc/systemd/system/multi-user.target.wants/piplayer-input.service
  chk "browser: session is NOT enabled at boot (default boot = direct orb)" bash -c '! ls etc/systemd/system/*.wants/piplayer-browser.service 2>/dev/null | grep -q .'
  chk "browser: direct orb still enabled" test -L etc/systemd/system/multi-user.target.wants/piplayer-orb.service
  chk "browser: orb unit conflicts with browser + waits for hand-over" bash -c 'grep -q "^Conflicts=.*piplayer-browser.service" etc/systemd/system/piplayer-orb.service && grep -q "piplayer-browser.service" etc/systemd/system/piplayer-orb.service && grep -q "ExecStartPre=.*ActiveState" etc/systemd/system/piplayer-orb.service'
  chk "browser: session unit conflicts with orb and always falls back to it" bash -c 'u=etc/systemd/system/piplayer-browser.service; grep -q "^Conflicts=.*piplayer-orb.service" $u && grep -q "^OnFailure=piplayer-orb.service" $u && grep -q "^OnSuccess=piplayer-orb.service" $u && grep -q "^Type=notify" $u && grep -q "^WatchdogSec=" $u && grep -q "^Environment=LIBSEAT_BACKEND=seatd" $u'
  chk "browser: no chromium accessibility-forcing mods (rpi-chromium-mods absent)" bash -c '! test -e etc/chromium.d/00-rpi-vars'
  chk "browser: orb knows how to run as overlay" grep -aq -e '--overlay' opt/piplayer/orb/piplayer-orb
fi
echo "== systemd-analyze verify (offline --root)"
for u in etc/systemd/system/piplayer-*.service etc/systemd/user/piplayer-*.service; do
  [ -e "$u" ] || continue
  out=$(chroot $M systemd-analyze verify --man=no /$u 2>&1 | grep -v 'sleep'); [ -z "$out" ] && ok "verify /$u" || { echo "$out" | head -5; bad "verify /$u"; }
done
for u in ssh.service NetworkManager.service avahi-daemon.service regenerate_ssh_host_keys.service rpi-resize.service; do
  out=$(chroot $M systemd-analyze verify --man=no $u 2>&1 | grep -viE 'apparmor|/proc|/sys|permission'); [ -z "$out" ] && ok "verify $u" || { echo "$out" | head -5; echo "(note) $u"; }
done
echo "== misc"
chk "no apt lists / no /tmp/piplayer-src" bash -c '[ -z "$(ls var/lib/apt/lists | grep -v lock | grep -v partial)" ] && ! test -e tmp/piplayer-src && ! test -e tmp/piplayer-build'
chk "no secrets left in /tmp /root" bash -c '! grep -rIl "psk=" tmp root 2>/dev/null | grep .'
echo "resolv.conf: $(readlink etc/resolv.conf || true) $(head -c 80 etc/resolv.conf | tr "\n" " ")"
echo "fs usage: $(df -h $M | tail -1)"
[ $FAIL = 0 ] && echo "ALL CHECKS PASSED" || { echo "SOME CHECKS FAILED"; exit 1; }
