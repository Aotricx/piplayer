#!/usr/bin/env bash
# Host-side tests: config handling in build/lib.sh and the ./piplayer helper.
# No Docker, no network, no Pi: `ssh` is replaced by a stub that records what it was asked to do
# and, when FAKE_EXEC=1, runs the remote command locally against stub systemctl/sudo.
#   bash build/tests/test_host.sh
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
FAIL=0
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1"; FAIL=1; }
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi; }
refute() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then fail "$d"; else pass "$d"; fi; }
has() { grep -qF -- "$2" "$1"; }

echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeKeyForTestsOnly test" > "$T/key.pub"
: > "$T/key"
config() { # config <file> [extra line...]
  local f="$1"; shift
  printf '%s\n' "HOSTNAME=test-pi" "SSH_PUBKEY=$T/key.pub" "$@" > "$f"
}

# ---- COMPONENTS in build/lib.sh ---------------------------------------------------------
lib() { # lib <config> -> validates and prints the resulting component list
  bash -c '. "$1/build/lib.sh"; pp_load_config "$2"; pp_validate >/dev/null 2>&1 || exit 1; echo "$PP_COMPONENTS"' _ "$REPO" "$1"
}
ALL="audio cast orb browser connect"
config "$T/default.env"
[ "$(lib "$T/default.env")" = "$ALL" ] && pass "COMPONENTS defaults to everything" || fail "COMPONENTS default (got '$(lib "$T/default.env")')"
config "$T/empty.env" "COMPONENTS="
[ "$(lib "$T/empty.env")" = "$ALL" ] && pass "empty COMPONENTS means everything" || fail "empty COMPONENTS"
config "$T/subset.env" 'COMPONENTS="orb cast  audio cast"'
[ "$(lib "$T/subset.env")" = "audio cast orb" ] && pass "COMPONENTS subset is de-duplicated, in install order" || fail "COMPONENTS subset (got '$(lib "$T/subset.env")')"
config "$T/unknown.env" "COMPONENTS=audio orb toaster"
refute "unknown component is rejected" lib "$T/unknown.env"
config "$T/noorb.env" "COMPONENTS=audio cast"
refute "orb cannot be omitted" lib "$T/noorb.env"
config "$T/noaudio.env" "COMPONENTS=orb cast"
refute "audio cannot be omitted" lib "$T/noaudio.env"
config "$T/glob.env" "COMPONENTS=audio orb *"
refute "a glob in COMPONENTS is not expanded" lib "$T/glob.env"
bash -c '. "$1/build/lib.sh"; pp_load_config "$2"; pp_validate >/dev/null && pp_stage "$3"' _ "$REPO" "$T/subset.env" "$T/stage"
[ "$(cat "$T/stage/components" 2>/dev/null)" = "audio cast orb" ] && pass "selected components are staged for the build container" || fail "stage/components"
for c in $ALL; do check "component dir $c has an installer" test -f "$REPO/$c/install.sh"; done

# ---- ./piplayer helper ------------------------------------------------------------------
mkdir -p "$T/bin"
cat > "$T/bin/ssh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$FAKE_LOG.args"
for last; do :; done
printf '%s' "$last" > "$FAKE_LOG.cmd"
case "$last" in *'tar -C'*) cat > "$FAKE_LOG.stdin" ;; esac
if [ "${FAKE_EXEC:-0}" = 1 ]; then exec bash -c "$last"; fi
STUB
cat > "$T/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
echo "systemctl $*" >> "$FAKE_LOG.calls"
case "$*" in
  "is-active -q piplayer-browser") [ "${FAKE_BROWSER:-inactive}" = active ] ;;
  "is-active "*) echo "${FAKE_STATE:-active}"; [ "${FAKE_STATE:-active}" = active ] ;;
esac
STUB
printf '#!/usr/bin/env bash\nexec "$@"\n' > "$T/bin/sudo"
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/sleep"
chmod +x "$T/bin/"*
pp() { # pp <config> <args...>
  local cfg="$1"; shift
  rm -f "$T"/log.*
  PATH="$T/bin:$PATH" FAKE_LOG="$T/log" PIPLAYER_CONFIG="$cfg" "$REPO/piplayer" "$@"
}

pp "$T/default.env" status >/dev/null 2>&1
check "ssh goes to player@<HOSTNAME>.local" has "$T/log.args" "player@test-pi.local"
check "ssh uses the private half of SSH_PUBKEY" has "$T/log.args" "$T/key"
for u in piplayer-spotify piplayer-spotify-meta piplayer-upnp piplayer-upnp-meta piplayer-exclusive piplayer-input piplayer-browser 'up-*.json'; do
  check "status reports $u" has "$T/log.cmd" "$u"
done
PIPLAYER_HOST=192.0.2.7 pp "$T/default.env" status >/dev/null 2>&1
check "PIPLAYER_HOST overrides the host" has "$T/log.args" "player@192.0.2.7"

FAKE_EXEC=1 pp "$T/default.env" restart >/dev/null 2>&1
check "restart restarts the orb" has "$T/log.calls" "systemctl restart piplayer-orb"
for u in piplayer-cast piplayer-shairport piplayer-spotify piplayer-upnp; do
  check "restart includes $u" has "$T/log.cmd" "$u"
done
FAKE_EXEC=1 FAKE_BROWSER=active pp "$T/default.env" restart >/dev/null 2>&1
refute "restart leaves a running browser session alone" has "$T/log.calls" "systemctl restart piplayer-orb"
config "$T/min.env" "COMPONENTS=audio orb"
pp "$T/min.env" restart >/dev/null 2>&1
check "restart (no cast/connect) still restarts AirPlay" has "$T/log.cmd" "piplayer-shairport"
refute "restart skips components left out of the image" grep -qE 'piplayer-(cast|spotify|upnp)' "$T/log.cmd"

FAKE_EXEC=1 pp "$T/default.env" browser >"$T/out" 2>&1; rc=$?
check "browser starts the browser unit" has "$T/log.calls" "systemctl start --no-block piplayer-browser"
[ $rc = 0 ] && pass "browser exits 0 once active" || fail "browser exit code $rc"
FAKE_EXEC=1 FAKE_STATE=failed pp "$T/default.env" browser >"$T/out" 2>&1; rc=$?
[ $rc != 0 ] && pass "browser exits non-zero if the unit never becomes active" || fail "browser reports success on failure"
check "browser prints the unit state" has "$T/out" "piplayer-browser: failed"
FAKE_EXEC=1 pp "$T/default.env" orb >"$T/out" 2>&1; rc=$?
check "orb starts the orb unit" has "$T/log.calls" "systemctl start --no-block piplayer-orb"
[ $rc = 0 ] && pass "orb exits 0 once active" || fail "orb exit code $rc"

pp "$T/default.env" deploy-browser >/dev/null 2>&1; rc=$?
[ $rc = 0 ] && pass "deploy-browser succeeds" || fail "deploy-browser exit code $rc"
tar -tzf "$T/log.stdin" > "$T/list" 2>/dev/null
for f in orb/install.sh orb/orb.c browser/install.sh browser/systemd/piplayer-browser.service; do
  check "deploy-browser ships $f" grep -qx "$f" "$T/list"
done
refute "deploy-browser ships no tests, caches or macOS metadata" grep -qE '^orb/tests|__pycache__|(^|/)\._' "$T/list"
check "deploy-browser runs both installers" grep -qE 'orb && sudo bash install.sh.*browser && sudo bash install.sh' "$T/log.cmd"

"$REPO/piplayer" help > "$T/help" 2>&1
for c in browser orb deploy-browser flash; do check "usage lists $c" grep -qE "^#   $c " "$T/help"; done
refute "usage prints only the comment header" grep -qv '^#' "$T/help"

[ $FAIL = 0 ] && echo "ALL HOST TESTS PASSED" || { echo "SOME HOST TESTS FAILED"; exit 1; }
