#!/bin/bash
# End-to-end scenarios against the REAL units in a privileged systemd container (see setup-container.sh):
# hand-over orb<->browser, hotkeys, overlay, screensaver, crash/hang fallbacks, audio, now-playing,
# profile persistence. Screenshots go to $SHOTS (grim, from the headless compositor).
# Prints PASS/FAIL per check; exit 1 if any failed.
set -u
E2E="$(cd "$(dirname "$0")" && pwd)"
SHOTS="${SHOTS:-/shots}"; mkdir -p "$SHOTS"
FAIL=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAIL=1; }
# wait_for <desc> <timeout-s> <cmd...>
wait_for() { local d="$1" t="$2"; shift 2; local i; for ((i = 0; i < t * 4; i++)); do if "$@" >/dev/null 2>&1; then pass "$d (${i}x0.25s)"; return 0; fi; sleep 0.25; done; fail "$d (timeout ${t}s)"; return 1; }
active()   { [ "$(systemctl is-active "$1")" = active ]; }
inactive() { [ "$(systemctl is-active "$1")" != active ] && [ "$(systemctl is-active "$1")" != activating ] && [ "$(systemctl is-active "$1")" != deactivating ]; }
overlay_up()   { pgrep -x piplayer-orb -a | grep -q -- '--overlay'; }
overlay_down() { ! overlay_up; }
nproc_of()     { pgrep -c -x "$1" 2>/dev/null; }
shot()  { wl grim "/tmp/$1.png" && cp "/tmp/$1.png" "$SHOTS/$1.png"; }
# ONLY="D E" runs just those sections
want() { [ -z "${ONLY:-}" ] || [[ " $ONLY " == *" $1 "* ]]; }
WWW_PID=""; WWW2_PID=""
trap '[ -n "$WWW_PID" ] && kill "$WWW_PID" 2>/dev/null; [ -n "$WWW2_PID" ] && kill "$WWW2_PID" 2>/dev/null' EXIT
# --- Orb button extension helpers (Chrome DevTools Protocol on :9222, see cdp.py)
cdp() { python3 "$E2E/cdp.py" "$@"; }
BTN='document.getElementById("piplayer-orb-button")'
# the button's centre in screen pixels (maximised window at 0,0; everything above the page counts as offset)
BTN_XY='(()=>{const r='"$BTN"'.shadowRoot.querySelector("button").getBoundingClientRect(); return Math.round(screenX+r.x+r.width/2)+" "+Math.round(screenY+outerHeight-innerHeight+r.y+r.height/2)})()'
BTN_GEOM='(()=>{const r='"$BTN"'.shadowRoot.querySelector("button").getBoundingClientRect(); return [Math.round(r.left),Math.round(r.top),Math.round(r.right),Math.round(r.bottom),innerWidth,innerHeight].join(" ")})()'
btn_present() { [ "$(cdp eval "$1" "!!$BTN && $BTN.shadowRoot.querySelector('button').textContent.trim() === 'Orb'")" = true ]; }
# move the pointer to absolute screen coordinates and left-click (a real wlroots pointer, like a mouse)
click_at() { wl wlrctl pointer move -6000 -6000; wl wlrctl pointer move "$1" "$2"; sleep 0.6; wl wlrctl pointer click left; }
# the pinned toolbar icon: the orb-coloured pixels in the toolbar strip of a screenshot -> "x y"
toolbar_icon_xy() { convert "$1" -crop 500x34+1180+46 +repage txt:- | python3 -c '
import re, sys
pts = []
for l in sys.stdin:
    m = re.match(r"(\d+),(\d+): \((\d+),(\d+),(\d+)", l)
    if m:
        x, y, r, g, b = map(int, m.groups())
        if b > 140 and g < 85 and r > 60 and b - r > 30: pts.append((x, y))
if len(pts) < 10: sys.exit(1)
print(1180 + sum(p[0] for p in pts) // len(pts), 46 + sum(p[1] for p in pts) // len(pts))'; }
overlay_env()  { tr "\0" "\n" < "/proc/$(pgrep -o -f "^/opt/piplayer/orb/piplayer-orb --overlay")/environ"; }
has_cookie() { python3 - "$1" <<'PY'
import sqlite3, shutil, sys, os
db = '/home/player/.config/piplayer-chromium/Default/Cookies'
shutil.copy(db, '/tmp/Cookies.copy')
if os.path.exists(db + '-journal'): shutil.copy(db + '-journal', '/tmp/Cookies.copy-journal')
sys.exit(0 if sqlite3.connect('/tmp/Cookies.copy').execute("select name from cookies where name=?", (sys.argv[1],)).fetchall() else 1)
PY
}
key()   { wl wtype "$@"; }
reset() { systemctl stop piplayer-browser 2>/dev/null; systemctl reset-failed 2>/dev/null; systemctl start piplayer-orb; wait_for "reset: orb active" 20 active piplayer-orb >/dev/null; }
start_browser() { systemctl start --no-block piplayer-browser; wait_for "browser session active (READY reported)" 40 active piplayer-browser; }
size() { wl wlr-randr --output HEADLESS-1 --custom-mode 1680x1050 >/dev/null 2>&1; }

if want A; then
echo "=== A. hand-over orb -> browser, hotkeys, overlay"
"$E2E/browser-env.sh" 0
pkill -f piplayer-mpris-bridge 2>/dev/null; true
reset
start_browser
wait_for "orb unit stopped while browser runs (Conflicts=)" 10 inactive piplayer-orb
[ -d /run/piplayer-browser ] && pass "mode marker /run/piplayer-browser exists" || fail "mode marker"
size
wait_for "chromium window running" 30 pgrep -x chromium
sleep 15; shot 01-browser-youtube-music
wait_for "Orb button is on the real music.youtube.com page" 30 btn_present music.youtube.com
read -r l t r b w h < <(cdp eval music.youtube.com "$BTN_GEOM" | tr -d '"')
{
  # YouTube Music: player bar = bottom 72 px, cast/avatar = top-right, sidebar = left
  if [ "$((h - b))" -ge 72 ] && [ "$t" -gt "$((h / 2))" ] && [ "$((w - r))" -ge 12 ]; then pass "button sits above the player bar and clear of the top-right (rect $l,$t-$r,$b in ${w}x${h})"; else fail "button placement ($l,$t,$r,$b in ${w}x${h})"; fi; }
shot 01b-youtube-music-orb-button
key -k F9
wait_for "F9 -> orb overlay appears (Wayland client)" 15 overlay_up
sleep 3; shot 02-orb-overlay-over-browser
[ "$(pgrep -x piplayer-orb | wc -l)" = 1 ] && pass "exactly one overlay orb" || fail "overlay count"
pgrep -x chromium >/dev/null && pass "chromium still running under the overlay" || fail "chromium died under overlay"
key -k a
wait_for "any key dismisses the overlay" 10 overlay_down
sleep 2; shot 03-back-to-browser
key -k F9; wait_for "F9 shows overlay" 15 overlay_up
sleep 2
key -k F9; wait_for "F9 again hides overlay (toggle)" 10 overlay_down

fi
if want B; then
echo "=== B. leaving browser mode: Ctrl+F9 -> orb, no leftovers"
key -M ctrl -k F9 -m ctrl
wait_for "Ctrl+F9 -> orb active again" 25 active piplayer-orb
wait_for "browser unit stopped" 15 inactive piplayer-browser
sleep 1
pgrep -x labwc >/dev/null && fail "labwc left running" || pass "no labwc left"
pgrep -x chromium >/dev/null && fail "chromium left running" || pass "no chromium left"
pgrep -f piplayer-mpris-bridge >/dev/null && fail "mpris bridge left running" || pass "no bridge left"
pgrep -x swayidle >/dev/null && fail "swayidle left running" || pass "no swayidle left"
[ -d /run/piplayer-browser ] && fail "mode marker left" || pass "mode marker removed"

fi
if want C; then
echo "=== C. fallbacks: the screen never stays black"
reset; start_browser
sleep 4; kill -9 "$(pgrep -x labwc | head -1)"
wait_for "labwc SIGKILL -> direct orb returns" 25 active piplayer-orb
reset; start_browser
sleep 4; kill -SEGV "$(pgrep -x labwc | head -1)"
wait_for "labwc SIGSEGV -> direct orb returns" 25 active piplayer-orb
reset; start_browser
wait_for "chromium up" 30 pgrep -x chromium; sleep 5
pkill -TERM -o -x chromium     # window closed on purpose (graceful exit 0)
wait_for "closing chromium -> back to direct orb" 25 active piplayer-orb
reset; start_browser
wait_for "chromium up" 30 pgrep -x chromium; sleep 4
c1=$(pgrep -o -x chromium); kill -KILL "$c1"
wait_for "one chromium crash -> chromium relaunched (still browser mode)" 30 bash -c 'p=$(pgrep -o -x chromium) && [ "$p" != "'"$c1"'" ]'
active piplayer-browser && pass "browser session survived one chromium crash" || fail "session died on 1 crash"
for i in 1 2; do sleep 4; kill -KILL "$(pgrep -o -x chromium)" 2>/dev/null; sleep 4; done
wait_for "repeated chromium crashes -> gives up, direct orb returns" 40 active piplayer-orb
reset; start_browser
sleep 4; kill -STOP "$(pgrep -x labwc | head -1)"
wait_for "frozen compositor (SIGSTOP): watchdog fails the unit -> direct orb returns" 80 active piplayer-orb
pgrep -x labwc >/dev/null && { pkill -KILL -x labwc; fail "labwc survived watchdog"; } || pass "frozen labwc was killed"
reset; start_browser
sleep 3; systemctl start piplayer-orb
wait_for "systemctl start piplayer-orb while in browser mode -> browser stops" 25 inactive piplayer-browser
wait_for "...and orb is active" 10 active piplayer-orb

fi
if want D; then
echo "=== D. screensaver after idle"
"$E2E/browser-env.sh" 0.2    # 12 s
reset; start_browser
size; sleep 1
# A real Pi has its keyboard attached all the time. A headless seat has none until a tool creates one,
# and a key sent in the same instant the keyboard appears is lost -- so keep one attached.
wl wtype -s 600000 -k Shift_L >/dev/null 2>&1 &
wait_for "orb overlay appears by itself after idle" 40 overlay_up
sleep 3; shot 05-orb-screensaver
key -k a
wait_for "a key dismisses the screensaver" 10 overlay_down
wait_for "...and it comes back after another idle period" 40 overlay_up
sleep 3
for _ in 1 2 3 4 5 6; do wl wlrctl pointer move 60 40 >/dev/null 2>&1; sleep 0.3; wl wlrctl pointer move -60 -40 >/dev/null 2>&1; sleep 0.3; overlay_down && break; done
wait_for "mouse movement dismisses the screensaver" 5 overlay_down
pkill -f "wtype -s 600000" 2>/dev/null
fi
if want E; then
echo "=== E. audio through PipeWire + MPRIS now-playing + profile persistence (local test page)"
mkdir -p /tmp/www && python3 - <<'PY'
import struct, math, wave
w = wave.open('/tmp/www/tone.wav', 'wb'); w.setnchannels(2); w.setsampwidth(2); w.setframerate(44100)
w.writeframes(b''.join(struct.pack('<hh', int(9000*math.sin(2*math.pi*440*i/44100)), int(9000*math.sin(2*math.pi*440*i/44100))) for i in range(44100*20)))
w.close()
open('/tmp/www/index.html', 'w').write('''<!doctype html><meta charset=utf-8><title>PiPlayer test page</title>
<body style="background:#123;color:#fff;font:40px sans-serif"><h1>PiPlayer browser test</h1><p id=s>starting</p>
<audio id=a src="tone.wav" loop autoplay></audio>
<script>
document.cookie = "pp_login=signed-in-sentinel; max-age=31536000; path=/";
// like YouTube Music while playing: ask "Leave site?" on close; "k" stores one more cookie (a fresh sign-in)
addEventListener('beforeunload', e => { e.preventDefault(); e.returnValue = 'leave?'; });
addEventListener('keydown', e => { if (e.key === 'k') { document.cookie = "pp_late=just-signed-in; max-age=31536000; path=/"; document.title = 'late cookie set'; } });
navigator.mediaSession.metadata = new MediaMetadata({title: "Browser Test Tone", artist: "PiPlayer QA", album: "E2E",
  artwork: [{src: "art.png", sizes: "256x256", type: "image/png"}]});
const a = document.getElementById('a'); a.play().then(()=>document.getElementById('s').textContent='playing').catch(e=>document.getElementById('s').textContent='blocked '+e);
</script>''')
PY
convert -size 256x256 gradient:'#ff6a88-#3a1c71' -swirl 200 /tmp/www/art.png
( cd /tmp/www && exec python3 -m http.server 8765 --bind 127.0.0.1 >/tmp/www.log 2>&1 ) &
WWW_PID=$!; sleep 1
"$E2E/browser-env.sh" 0 http://127.0.0.1:8765/
reset; start_browser; size
wait_for "chromium stream appears in the PipeWire/Pulse session (sink-input)" 40 bash -c 'wl pactl list sink-inputs short | grep -q .'
wl pactl list sink-inputs | grep -E "application.name|media.name" | head -4
wait_for "MPRIS bridge wrote nowplaying-browser.json (playing)" 30 bash -c 'grep -q "\"state\": \"playing\"" /run/user/1000/piplayer/nowplaying-browser.json'
cat /run/user/1000/piplayer/nowplaying-browser.json
grep -q "Browser Test Tone" /run/user/1000/piplayer/nowplaying-browser.json && pass "title/artist from the page's media session" || fail "now-playing content"
python3 - <<'PY' && pass "artwork from the page is a local PNG/JPEG the orb can load" || fail "artwork not usable"
import json
d = json.load(open('/run/user/1000/piplayer/nowplaying-browser.json'))
b = open(d['art'], 'rb').read(16)
assert d['art'] and (b[:3] == b'\xff\xd8\xff' or b[:8] == b'\x89PNG\r\n\x1a\n'), (d['art'], b)
PY
key -k F9; wait_for "overlay up while tone plays" 15 overlay_up; sleep 8; shot 06-overlay-with-browser-nowplaying
key -k a; wait_for "overlay down" 10 overlay_down
sleep 5; shot 07-browser-test-page
# leave within the 30 s before Chromium's periodic cookie flush: only a graceful quit keeps this one
key -k k; sleep 1
key -M ctrl -k F9 -m ctrl
wait_for "back to orb" 25 active piplayer-orb
[ ! -e /run/user/1000/piplayer/nowplaying-browser.json ] && pass "nowplaying-browser.json removed when the browser closed" || fail "stale nowplaying-browser.json"
has_cookie pp_login && pass "cookie persisted in the Chromium profile" || fail "cookie not persisted"
has_cookie pp_late && pass "cookie set seconds before leaving persisted (graceful quit, despite 'Leave site?')" || fail "late cookie lost on leaving browser mode"
reset; start_browser
wait_for "chromium relaunch finds the profile (no crash/restore bubble state)" 30 pgrep -x chromium
sleep 8; shot 08-second-launch-same-profile
reset
fi

if want F; then
echo "=== F. Orb button extension (toolbar icon, page button, native host -> overlay)"
mkdir -p /tmp/wwwf && cat > /tmp/wwwf/index.html <<'HTML'
<!doctype html><meta charset=utf-8><title>Orb button test page</title>
<body style="background:#123;color:#fff;font:32px sans-serif"><h1>Orb button test page</h1><p>bottom right: the Orb button</p></body>
HTML
( cd /tmp/wwwf && exec python3 -m http.server 8766 --bind 127.0.0.1 >/tmp/wwwf.log 2>&1 ) &
WWW2_PID=$!; sleep 1
"$E2E/browser-env.sh" 0 http://127.0.0.1:8766/
reset; start_browser; size
# like section D: a real Pi has its keyboard attached from the start; a headless seat has none until a
# tool creates one, and the first key after that is lost. Pointer-only steps come first here.
wl wtype -s 600000 -k Shift_L >/dev/null 2>&1 &
wait_for "extension service worker is running (loaded by --load-extension, fixed ID)" 40 bash -c "curl -s localhost:9222/json | grep -q 'chrome-extension://kckafbaeffkpobofheokajphiaplkfof/background.js'"
pgrep -a chromium | head -1 | grep -q -- '--load-extension=/opt/piplayer/browser/extension' && pass "chromium really runs with --load-extension (no policy route needed on this build)" || fail "--load-extension missing from the command line"
wait_for "Orb button present on the test page (first tab, loaded at launch)" 30 btn_present 127.0.0.1:8766
read -r l t r b w h < <(cdp eval 127.0.0.1:8766 "$BTN_GEOM" | tr -d '"')
{
  if [ "$((w - r))" -ge 12 ] && [ "$((h - b))" -ge 12 ] && [ "$t" -gt "$((h / 2))" ] && [ "$l" -gt "$((w / 2))" ]; then pass "button is in the bottom-right corner (rect $l,$t-$r,$b in ${w}x${h})"; else fail "button geometry ($l,$t,$r,$b in ${w}x${h})"; fi; }
[ "$(cdp eval 127.0.0.1:8766 "$BTN.shadowRoot.querySelector('svg') !== null")" = true ] && pass "button has an icon" || fail "button icon"
sleep 2; shot 09-orb-button-on-page
cdp eval 127.0.0.1:8766 "(async()=>{await document.documentElement.requestFullscreen(); await new Promise(r=>setTimeout(r,500)); return getComputedStyle($BTN).display})()" | grep -q none && pass "button hidden while the page is fullscreen" || fail "button visible in fullscreen"
cdp eval 127.0.0.1:8766 "(async()=>{await document.exitFullscreen(); await new Promise(r=>setTimeout(r,500)); return getComputedStyle($BTN).display})()" | grep -q none && fail "button stays hidden after fullscreen" || pass "button is back after leaving fullscreen"
sleep 1
# 1. the page button: a real pointer click
overlay_down && pass "overlay is down before the click" || fail "overlay already up"
read -r X Y < <(cdp eval 127.0.0.1:8766 "$BTN_XY" | tr -d '"'); echo "button at $X,$Y"
click_at "$X" "$Y"
wait_for "clicking the Orb button shows the orb overlay (extension -> native host -> piplayer-orb-overlay show)" 15 overlay_up
sleep 3; shot 10-orb-after-button-click
overlay_env | grep -q '^PIPLAYER_OVERLAY_GRACE=1.5$' && pass "overlay was started by the native host (grace period env present, not F9)" || fail "overlay not started via the host"
[ "$(pgrep -x piplayer-orb | wc -l)" = 1 ] && pass "exactly one overlay orb" || fail "overlay count"
# the extension's own call, from its service worker: with the overlay already up, "show" must keep it up
[ "$(cdp sw "new Promise(res => chrome.runtime.sendNativeMessage('com.piplayer.orb', {cmd: 'show'}, r => res(JSON.stringify(r || chrome.runtime.lastError.message))))" | tr -d '\\')" = '"{"ok":true}"' ] \
  && pass "native host replies {ok:true} to the extension's sendNativeMessage" || fail "native host reply"
sleep 2
overlay_up && [ "$(pgrep -x piplayer-orb | wc -l)" = 1 ] && pass "show while the overlay is up keeps it up (does not toggle it off)" || fail "show toggled the overlay"
[ "$(cdp sw "new Promise(res => chrome.runtime.sendNativeMessage('com.piplayer.orb', {cmd: 'hide'}, r => res(r.ok)))")" = false ] && pass "host rejects commands other than show" || fail "host accepted a bogus command"
sleep 1; key -k a
wait_for "any key dismisses it again" 15 overlay_down
sleep 2
# 2. the toolbar icon (pinned by policy): real click on it
shot 11-toolbar-pinned
if read -r TX TY < <(toolbar_icon_xy /tmp/11-toolbar-pinned.png); then
  pass "extension icon is pinned in the toolbar (at $TX,$TY)"
  click_at "$TX" "$TY"
  wait_for "clicking the toolbar icon shows the orb overlay" 15 overlay_up
  sleep 2; key -k a; wait_for "dismissed again" 15 overlay_down
else
  fail "extension icon not found pinned in the toolbar"
fi
# 3. the button reaches a page that was already open before the extension was registered, and survives navigation
cdp eval 127.0.0.1:8766 "location.href = 'http://127.0.0.1:8766/?second'" >/dev/null; sleep 3
wait_for "button present again after navigating to another page" 15 btn_present 127.0.0.1:8766
pkill -f "wtype -s 600000" 2>/dev/null
kill "$WWW2_PID" 2>/dev/null; WWW2_PID=""
reset
fi

[ "$FAIL" = 0 ] && echo "ALL E2E CHECKS PASSED" || { echo "SOME E2E CHECKS FAILED"; exit 1; }
