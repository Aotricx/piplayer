#!/bin/bash
# browser-env.sh <idle-minutes> [url] [watchdog-sec]  -- (re)write the browser unit's headless drop-in
IDLE="${1:-0}"; URL="${2:-https://music.youtube.com}"; WD="${3:-20}"
cat > /etc/systemd/system/piplayer-browser.service.d/test.conf <<EOT
[Service]
StandardInput=null
TTYPath=
TTYReset=no
TTYVHangup=no
TTYVTDisallocate=no
Environment=WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1
Environment="PIPLAYER_BROWSER_FLAGS=--disable-gpu --ignore-certificate-errors --autoplay-policy=no-user-gesture-required --remote-debugging-port=9222"
Environment=PIPLAYER_BROWSER_IDLE_MIN=$IDLE
Environment=PIPLAYER_BROWSER_URL=$URL
WatchdogSec=$WD
EOT
systemctl daemon-reload
