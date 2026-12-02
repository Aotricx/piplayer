#!/usr/bin/env bash
# Shared host-side helpers: config parsing + validation, staging, portable hashing.
# Sourced by build.sh, verify-image.sh and the `piplayer` helper. No secrets are ever printed.

PP_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PP_REPO="$(cd "$PP_HERE/.." && pwd)"

pp_err()  { echo "ERROR: $*" >&2; }
pp_warn() { echo "WARNING: $*" >&2; }
pp_die()  { pp_err "$*"; exit 1; }

pp_sha256() { # pp_sha256 <file> -> hex digest
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}
pp_size() { wc -c < "$1" | tr -d ' '; }

# ---- config ---------------------------------------------------------------------------
# Config path: --config arg > $PIPLAYER_CONFIG > <repo>/config.env
pp_config_path() { printf '%s' "${1:-${PIPLAYER_CONFIG:-$PP_REPO/config.env}}"; }

# shellcheck disable=SC2088
TILDE_SLASH="~/"
pp_expand_tilde() { # leading ~ -> $HOME
  if [ "$1" = "~" ]; then printf '%s' "$HOME"
  elif [ "${1:0:2}" = "$TILDE_SLASH" ]; then printf '%s' "$HOME/${1:2}"
  else printf '%s' "$1"; fi
}

# Every component, in install order. audio (the sound system) and orb (the screen) are required.
PP_ALL_COMPONENTS="audio cast orb browser connect"
pp_has_component() { case " $PP_COMPONENTS " in *" $1 "*) return 0;; esac; return 1; }

# pp_load_config <file>   -> sets PP_* variables (defaults applied). Missing file = all defaults.
pp_load_config() {
  local file="$1" line key val
  PP_WIFI_SSID=""; PP_WIFI_PSK=""; PP_WIFI_COUNTRY="US"; PP_TIMEZONE="Etc/UTC"
  PP_HOSTNAME="piplayer"; PP_DEVICE_NAME="PiPlayer"; PP_SSH_PUBKEY=""
  PP_PLAYER_PASSWORD=""; PP_EXTRA_CA_FILE=""; PP_COMPONENTS="$PP_ALL_COMPONENTS"
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in ''|'#'*|[[:space:]]*'#'*) continue;; esac
    line="${line#"${line%%[![:space:]]*}"}"          # trim leading space
    line="${line#export }"
    [[ "$line" =~ ^([A-Z_]+)=(.*)$ ]] || { pp_warn "ignoring unparsable line in $file"; continue; }
    key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
    if [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]]; then val="${BASH_REMATCH[1]}"; fi
    case "$key" in
      WIFI_SSID) PP_WIFI_SSID="$val";;       WIFI_PSK) PP_WIFI_PSK="$val";;
      WIFI_COUNTRY) [ -n "$val" ] && PP_WIFI_COUNTRY="$val";;
      TIMEZONE) [ -n "$val" ] && PP_TIMEZONE="$val";;
      HOSTNAME) [ -n "$val" ] && PP_HOSTNAME="$val";;
      DEVICE_NAME) [ -n "$val" ] && PP_DEVICE_NAME="$val";;
      SSH_PUBKEY) PP_SSH_PUBKEY="$val";;     PLAYER_PASSWORD) PP_PLAYER_PASSWORD="$val";;
      EXTRA_CA_FILE) PP_EXTRA_CA_FILE="$val";;
      COMPONENTS) [ -n "$val" ] && PP_COMPONENTS="$val";;
      *) pp_warn "unknown key $key in $file (ignored)";;
    esac
  done < "$file"
  PP_SSH_PUBKEY="$(pp_expand_tilde "$PP_SSH_PUBKEY")"
  PP_EXTRA_CA_FILE="$(pp_expand_tilde "$PP_EXTRA_CA_FILE")"
  if [ -z "$PP_SSH_PUBKEY" ]; then
    for k in "$HOME/.ssh/id_ed25519.pub" "$HOME/.ssh/id_rsa.pub"; do
      [ -f "$k" ] && { PP_SSH_PUBKEY="$k"; break; }
    done
  fi
  return 0
}

# pp_validate: prints every problem; returns 1 if any.
pp_validate() {
  local bad=0 n
  e() { pp_err "$*"; bad=1; }
  if [ -n "$PP_WIFI_SSID" ]; then
    n=$(printf '%s' "$PP_WIFI_SSID" | LC_ALL=C wc -c | tr -d ' ')
    [ "$n" -le 32 ] || e "WIFI_SSID is $n bytes; an SSID can be at most 32 bytes."
    case "$PP_WIFI_SSID" in *[[:cntrl:]]*) e "WIFI_SSID contains control characters.";; esac
    n=$(printf '%s' "$PP_WIFI_PSK" | LC_ALL=C wc -c | tr -d ' ')
    if [ -z "$PP_WIFI_PSK" ]; then e "WIFI_PSK is empty. Set the Wi-Fi passphrase (8-63 characters), or clear WIFI_SSID to skip Wi-Fi (open networks are not supported)."
    elif [[ "$PP_WIFI_PSK" =~ ^[0-9A-Fa-f]{64}$ ]]; then :
    elif [ "$n" -lt 8 ] || [ "$n" -gt 63 ]; then e "WIFI_PSK must be 8-63 characters (or 64 hex digits); yours is $n. (Length only; the value is never printed.)"
    fi
    case "$PP_WIFI_PSK" in *[[:cntrl:]]*) e "WIFI_PSK contains control characters.";; esac
  else
    [ -z "$PP_WIFI_PSK" ] || pp_warn "WIFI_PSK is set but WIFI_SSID is empty; Wi-Fi will be skipped."
  fi
  [[ "$PP_WIFI_COUNTRY" =~ ^[A-Za-z]{2}$ ]] || e "WIFI_COUNTRY must be a 2-letter country code (e.g. US, GB, DE); got '$PP_WIFI_COUNTRY'."
  PP_WIFI_COUNTRY="$(printf '%s' "$PP_WIFI_COUNTRY" | tr '[:lower:]' '[:upper:]')"
  [[ "$PP_TIMEZONE" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ ]] || e "TIMEZONE '$PP_TIMEZONE' is not a valid IANA name (e.g. Etc/UTC, America/New_York)."
  if [ -d /usr/share/zoneinfo ] && [ ! -f "/usr/share/zoneinfo/$PP_TIMEZONE" ]; then
    e "TIMEZONE '$PP_TIMEZONE' not found in zoneinfo (try e.g. Etc/UTC, Europe/Berlin, America/Chicago)."
  fi
  PP_HOSTNAME="$(printf '%s' "$PP_HOSTNAME" | tr '[:upper:]' '[:lower:]')"
  [[ "$PP_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || e "HOSTNAME '$PP_HOSTNAME' is invalid: use letters, digits and '-', 1-63 chars, not starting/ending with '-'."
  case "$PP_DEVICE_NAME" in
    *[\"\\\$\`]*|*[[:cntrl:]]*) e 'DEVICE_NAME must not contain  " \ $ `  or control characters.';;
  esac
  [ "${#PP_DEVICE_NAME}" -le 64 ] || e "DEVICE_NAME is too long (max 64 characters)."
  if [ -z "$PP_SSH_PUBKEY" ]; then
    e "no SSH public key found. Set SSH_PUBKEY in config.env, or create one: ssh-keygen -t ed25519"
  elif [ ! -f "$PP_SSH_PUBKEY" ]; then
    e "SSH_PUBKEY file not found: $PP_SSH_PUBKEY"
  elif grep -q 'PRIVATE KEY' "$PP_SSH_PUBKEY"; then
    e "SSH_PUBKEY points at a PRIVATE key; give the matching .pub file."
  elif ! grep -qE '^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-|sk-ssh-|sk-ecdsa-)' "$PP_SSH_PUBKEY"; then
    e "SSH_PUBKEY ($PP_SSH_PUBKEY) does not look like an SSH public key (should start with ssh-ed25519, ssh-rsa, ...)."
  fi
  if [ -n "$PP_EXTRA_CA_FILE" ]; then
    if [ ! -f "$PP_EXTRA_CA_FILE" ]; then e "EXTRA_CA_FILE not found: $PP_EXTRA_CA_FILE"
    elif ! grep -q 'BEGIN CERTIFICATE' "$PP_EXTRA_CA_FILE"; then e "EXTRA_CA_FILE has no PEM certificate (-----BEGIN CERTIFICATE-----)."; fi
  fi
  case "$PP_PLAYER_PASSWORD" in *[[:cntrl:]]*) e "PLAYER_PASSWORD contains control characters.";; esac
  local words=() c ordered=""
  read -r -a words <<<"$PP_COMPONENTS"        # split without expanding globs
  PP_COMPONENTS="${words[*]-}"
  for c in ${words[@]+"${words[@]}"}; do
    case " $PP_ALL_COMPONENTS " in *" $c "*) ;; *) e "COMPONENTS: unknown component '$c' (choose from: $PP_ALL_COMPONENTS).";; esac
  done
  { pp_has_component audio && pp_has_component orb; } || e "COMPONENTS must include audio and orb (the sound system and the screen)."
  for c in $PP_ALL_COMPONENTS; do ! pp_has_component "$c" || ordered="$ordered $c"; done
  [ $bad = 1 ] || PP_COMPONENTS="${ordered# }"
  return $bad
}

# pp_stage <dir>: write validated values as raw files (mode 600) for the build container.
# Values are written with printf '%s' (byte exact, no trailing newline).
pp_stage() {
  local d="$1"
  mkdir -p "$d"; chmod 700 "$d"; umask 077
  printf '%s' "$PP_WIFI_SSID"      > "$d/ssid"
  printf '%s' "$PP_WIFI_PSK"       > "$d/psk"
  printf '%s' "$PP_WIFI_COUNTRY"   > "$d/country"
  printf '%s' "$PP_TIMEZONE"       > "$d/timezone"
  printf '%s' "$PP_HOSTNAME"       > "$d/hostname"
  printf '%s' "$PP_DEVICE_NAME"    > "$d/devname"
  printf '%s' "$PP_PLAYER_PASSWORD" > "$d/password"
  printf '%s' "$PP_COMPONENTS"      > "$d/components"
  cp "$PP_SSH_PUBKEY" "$d/authorized_keys"
  : > "$d/ca.pem"
  [ -n "$PP_EXTRA_CA_FILE" ] && cp "$PP_EXTRA_CA_FILE" "$d/ca.pem"
  chmod 600 "$d"/*
  chmod 755 "$d"   # container root reads via bind mount; the parent dir (.cache) is user-only
}

# Docker host checks shared by build.sh / verify-image.sh: reachable, can run arm64 containers.
pp_check_docker() {
  command -v docker >/dev/null 2>&1 || pp_die "docker not found. Install Docker Desktop, OrbStack or colima (macOS), or Docker Engine (Linux)."
  docker info >/dev/null 2>&1 || pp_die "docker is installed but not reachable. Start it (Docker Desktop / OrbStack / 'colima start --arch aarch64 --vm-type vz --cpu 6 --memory 8 --disk 60')."
  local arch; arch="$(docker info --format '{{.Architecture}}' 2>/dev/null || true)"
  case "$arch" in
    aarch64|arm64) return 0;;
  esac
  if docker run --rm --platform linux/arm64 debian:trixie true >/dev/null 2>&1; then
    pp_warn "Docker host is $arch but can already run arm64 containers (emulated); the build will be slow (30+ min)."
    return 0
  fi
  if [ "${PIPLAYER_NO_BINFMT:-0}" = 1 ]; then
    pp_die "Docker host is $arch and cannot run arm64 containers. Register qemu:  docker run --privileged --rm tonistiigi/binfmt --install arm64"
  fi
  echo "Docker host is $arch: registering arm64 emulation (qemu binfmt) via a one-off privileged container:"
  echo "  docker run --privileged --rm tonistiigi/binfmt --install arm64"
  docker run --privileged --rm tonistiigi/binfmt --install arm64 >/dev/null \
    && docker run --rm --platform linux/arm64 debian:trixie true >/dev/null 2>&1 \
    || pp_die "could not enable arm64 emulation. Run it yourself and retry, or build on an arm64 machine (Apple Silicon Mac, Pi 5, arm64 Linux)."
  pp_warn "building under qemu emulation is slow (expect 30-60+ min). A native arm64 host takes ~10 min."
}
