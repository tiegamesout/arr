#!/usr/bin/env bash
# One-shot installer for the *arr stack (PIA VPN killswitch edition):
# gluetun, qBittorrent, vpn-watchdog, FlareSolverr, Seerr, Prowlarr, Radarr, Sonarr, Tautulli, Portainer
# Optional flags: --setup-smb  --setup-media
set -euo pipefail

REPO_RAW="https://raw.githubusercontent.com/tiegamesout/arr/main"

FORCE_SMB=0
FORCE_MEDIA=0
for arg in "$@"; do
  case "$arg" in
    --setup-smb)   FORCE_SMB=1 ;;
    --setup-media) FORCE_MEDIA=1 ;;
  esac
done

UPDATING=0
INSTALL_DIR="${INSTALL_DIR:-$HOME/arr-stack}"
CONFIG_DIR="$INSTALL_DIR/config"
DATA_DIR="${DATA_DIR:-$HOME/data}"

# File patterns qBittorrent will refuse to download (newline-separated when sent to API)
QBIT_EXCLUDED_FILES='*.iso\n*.exe\n*.lnk\n*.scr\n*.bat\n*.cmd\n*.com\n*.msi\n*.vbs\n*.ps1\n*.zipx\n*.arj\n*.pif\n*.apk\n*.dmg\n*.url\n*.hta'

say() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
ask() { # ask "Prompt" "default" (reads from terminal even when piped via curl)
  local reply
  read -r -p "$1 [${2:-}]: " reply </dev/tty || true
  echo "${reply:-$2}"
}
ask_secret() {
  local reply
  read -r -s -p "$1: " reply </dev/tty || true
  echo >&2
  echo "$reply"
}

set_env_var() { # $1=KEY $2=VALUE
  local key="$1" val="$2" env_file="$INSTALL_DIR/.env" tmp
  tmp="$(mktemp)"
  if [ -f "$env_file" ]; then
    grep -v "^${key}=" "$env_file" > "$tmp" || true
  fi
  printf "%s='%s'\n" "$key" "$val" >> "$tmp"
  mv "$tmp" "$env_file"
  chmod 600 "$env_file"
}

# --- 1. Docker -------------------------------------------------------------
if ! command -v docker >/dev/null 2>&1; then
  say "Docker not found. Installing..."
  curl -fsSL https://get.docker.com | sh
  sudo usermod -aG docker "$USER" || true
fi

DOCKER="docker"
if ! docker info >/dev/null 2>&1; then DOCKER="sudo docker"; fi
if ! $DOCKER compose version >/dev/null 2>&1; then
  echo "Docker Compose plugin missing. Install 'docker-compose-plugin' and re-run." >&2
  exit 1
fi

# --- 2. Storage & Optional SMB Offload to Plex/Jellyfin VM -----------------
REMOTE_MOUNT=""
SEED_MINS=""

setup_smb_offload() {
  say "Remote SMB Offload (Plex / Jellyfin / NAS)"
  echo "Downloads happen locally on this VM, then Radarr/Sonarr move completed"
  echo "media to your SMB share and delete the local download once seeding ends."
  echo "Example share path: //192.168.0.50/media"
  local smb_share smb_user smb_pass mount_point creds_file fstab_line
  smb_share="$(ask 'SMB share path (//IP/share)' '')"
  smb_share="${smb_share%/}"
  case "$smb_share" in //*) ;; *) echo "SMB share must start with // (e.g. //192.168.0.50/media)" >&2; exit 1;; esac

  smb_user="$(ask 'SMB username (leave blank for guest)' '')"
  if [ -n "$smb_user" ]; then
    smb_pass="$(ask_secret 'SMB password')"
  else
    smb_pass=""
  fi
  mount_point="$(ask 'Local mount point for the remote share' "${REMOTE_MOUNT:-/mnt/arr-remote}")"
  mount_point="${mount_point/#\~/$HOME}"
  mount_point="${mount_point%/}"
  SEED_MINS="$(ask 'Max seeding time in minutes before deleting local copy (0 = right after download)' "${SEED_MINS:-60}")"

  if ! command -v mount.cifs >/dev/null 2>&1; then
    say "Installing cifs-utils for SMB mounting..."
    if command -v apt-get >/dev/null 2>&1; then
      sudo apt-get update -qq && sudo apt-get install -y -qq cifs-utils
    elif command -v dnf >/dev/null 2>&1; then
      sudo dnf install -y -q cifs-utils
    else
      echo "Please install cifs-utils manually and re-run." >&2; exit 1
    fi
  fi

  sudo mkdir -p "$mount_point"
  local auth_opt="guest"
  if [ -n "$smb_user" ]; then
    creds_file="/etc/arr-smb.creds"
    printf 'username=%s\npassword=%s\n' "$smb_user" "$smb_pass" | sudo tee "$creds_file" >/dev/null
    sudo chmod 600 "$creds_file"
    auth_opt="credentials=$creds_file"
  fi

  fstab_line="$smb_share $mount_point cifs $auth_opt,uid=$(id -u),gid=$(id -g),file_mode=0775,dir_mode=0775,iocharset=utf8,_netdev,nofail,x-systemd.automount 0 0"
  if grep -Fq " $mount_point " /etc/fstab; then
    echo "Replacing existing /etc/fstab entry for $mount_point"
    local tmp_fstab
    tmp_fstab="$(mktemp)"
    grep -Fv " $mount_point " /etc/fstab > "$tmp_fstab" || true
    echo "$fstab_line" >> "$tmp_fstab"
    sudo cp "$tmp_fstab" /etc/fstab
    rm -f "$tmp_fstab"
  else
    echo "$fstab_line" | sudo tee -a /etc/fstab >/dev/null
    echo "Added SMB mount to /etc/fstab"
  fi

  sudo systemctl daemon-reload 2>/dev/null || true
  if mountpoint -q "$mount_point"; then
    sudo umount "$mount_point" 2>/dev/null || true
  fi
  sudo mount "$mount_point" || { echo "Failed to mount $smb_share at $mount_point. Check IP/share/credentials." >&2; exit 1; }
  echo "Mounted $smb_share -> $mount_point"
  mkdir -p "$mount_point/Movies" "$mount_point/TV"
  REMOTE_MOUNT="$mount_point"
}

MEDIA_SERVER=""
MEDIA_HOST=""
MEDIA_PORT=""
MEDIA_TOKEN=""

setup_media_server() {
  say "Media server auto-scan (optional — press Enter to skip)"
  MEDIA_SERVER="$(ask 'Media server to notify on import (plex, jellyfin, or none)' "${MEDIA_SERVER:-none}")"
  MEDIA_SERVER="${MEDIA_SERVER,,}"
  if [ "$MEDIA_SERVER" = "plex" ]; then
    MEDIA_HOST="$(ask 'Plex server IP/hostname (e.g. 192.168.0.50)' "$MEDIA_HOST")"
    MEDIA_PORT="$(ask 'Plex port' "${MEDIA_PORT:-32400}")"
    MEDIA_TOKEN="$(ask_secret 'Plex X-Plex-Token')"
  elif [ "$MEDIA_SERVER" = "jellyfin" ]; then
    MEDIA_HOST="$(ask 'Jellyfin server IP/hostname (e.g. 192.168.0.50)' "$MEDIA_HOST")"
    MEDIA_PORT="$(ask 'Jellyfin port' "${MEDIA_PORT:-8096}")"
    MEDIA_TOKEN="$(ask_secret 'Jellyfin API Key')"
  else
    MEDIA_SERVER=""
    MEDIA_HOST=""
    MEDIA_PORT=""
    MEDIA_TOKEN=""
  fi
}

mkdir -p "$INSTALL_DIR"
if [ -f "$INSTALL_DIR/.env" ]; then
  UPDATING=1
  DATA_DIR="$(grep '^DATA_DIR=' "$INSTALL_DIR/.env" | cut -d= -f2- | tr -d "'")"
  REMOTE_MOUNT="$(grep '^REMOTE_MOUNT=' "$INSTALL_DIR/.env" | cut -d= -f2- | tr -d "'" || true)"
  SEED_MINS="$(grep '^SEED_MINS=' "$INSTALL_DIR/.env" | cut -d= -f2- | tr -d "'" || true)"
  MEDIA_SERVER="$(grep '^MEDIA_SERVER=' "$INSTALL_DIR/.env" | cut -d= -f2- | tr -d "'" || true)"
  MEDIA_HOST="$(grep '^MEDIA_HOST=' "$INSTALL_DIR/.env" | cut -d= -f2- | tr -d "'" || true)"
  MEDIA_PORT="$(grep '^MEDIA_PORT=' "$INSTALL_DIR/.env" | cut -d= -f2- | tr -d "'" || true)"
  MEDIA_TOKEN="$(grep '^MEDIA_TOKEN=' "$INSTALL_DIR/.env" | cut -d= -f2- | tr -d "'" || true)"

  say ".env already exists, keeping existing settings (update mode)"

  if [ "$FORCE_SMB" = 1 ]; then
    setup_smb_offload
    set_env_var "REMOTE_MOUNT" "$REMOTE_MOUNT"
    set_env_var "SEED_MINS" "$SEED_MINS"
  elif [ -z "$REMOTE_MOUNT" ]; then
    USE_SMB="$(ask 'SMB offload to a separate Plex/Jellyfin/NAS share is not set up. Set it up now? (y/n)' 'n')"
    if [ "${USE_SMB,,}" = "y" ] || [ "${USE_SMB,,}" = "yes" ]; then
      setup_smb_offload
      set_env_var "REMOTE_MOUNT" "$REMOTE_MOUNT"
      set_env_var "SEED_MINS" "$SEED_MINS"
    fi
  fi

  if [ "$FORCE_MEDIA" = 1 ]; then
    setup_media_server
    set_env_var "MEDIA_SERVER" "$MEDIA_SERVER"
    set_env_var "MEDIA_HOST" "$MEDIA_HOST"
    set_env_var "MEDIA_PORT" "$MEDIA_PORT"
    set_env_var "MEDIA_TOKEN" "$MEDIA_TOKEN"
  elif [ -z "$MEDIA_SERVER" ]; then
    USE_MEDIA="$(ask 'Plex/Jellyfin auto-scan notifications are not set up. Set them up now? (y/n)' 'n')"
    if [ "${USE_MEDIA,,}" = "y" ] || [ "${USE_MEDIA,,}" = "yes" ]; then
      setup_media_server
      set_env_var "MEDIA_SERVER" "$MEDIA_SERVER"
      set_env_var "MEDIA_HOST" "$MEDIA_HOST"
      set_env_var "MEDIA_PORT" "$MEDIA_PORT"
      set_env_var "MEDIA_TOKEN" "$MEDIA_TOKEN"
    fi
  fi
else
  say "Local storage for downloads"
  echo "Torrents (and media, unless using SMB offload) will be stored here."
  DATA_DIR="$(ask 'Local base folder' "$DATA_DIR")"
  DATA_DIR="${DATA_DIR/#\~/$HOME}"
  DATA_DIR="${DATA_DIR%/}"

  USE_SMB="$(ask 'Transfer finished downloads to a separate Plex/Jellyfin/NAS SMB share and delete local copies? (y/n)' 'n')"
  if [ "${USE_SMB,,}" = "y" ] || [ "${USE_SMB,,}" = "yes" ]; then
    setup_smb_offload
  fi

  say "Private Internet Access (PIA) setup"
  echo "Use your PIA *username* (looks like p1234567) and password."
  TZ_GUESS="$(cat /etc/timezone 2>/dev/null || echo America/Los_Angeles)"
  TZ_VAL="$(ask 'Timezone' "$TZ_GUESS")"
  PIA_USER="$(ask 'PIA username' '')"
  PIA_PASSWORD="$(ask_secret 'PIA password')"
  PIA_REGION="$(ask 'PIA region (e.g. US East, US California, CA Toronto, Netherlands)' 'US East')"
  PIA_PF="$(ask 'Enable PIA port forwarding? (on/off)' 'off')"
  LAN_SUBNETS="$(ask 'Your LAN subnet(s), comma separated' '192.168.0.0/16,172.16.0.0/12')"

  if [ -z "$PIA_USER" ] || [ -z "$PIA_PASSWORD" ]; then
    echo "PIA username/password are required (gluetun can't connect without them)." >&2
    exit 1
  fi

  setup_media_server

  cat > "$INSTALL_DIR/.env" <<ENVEND
# ---- General ----
PUID=$(id -u)
PGID=$(id -g)
TZ=$TZ_VAL
CONFIG_DIR=$CONFIG_DIR
DATA_DIR=$DATA_DIR
REMOTE_MOUNT='$REMOTE_MOUNT'
SEED_MINS='$SEED_MINS'

# ---- PIA VPN (gluetun) ----
PIA_USER='$PIA_USER'
PIA_PASSWORD='$PIA_PASSWORD'
PIA_REGION=$PIA_REGION
PIA_PORT_FORWARDING=$PIA_PF
LAN_SUBNETS=$LAN_SUBNETS

# ---- Plex / Jellyfin (optional) ----
MEDIA_SERVER='$MEDIA_SERVER'
MEDIA_HOST='$MEDIA_HOST'
MEDIA_PORT='$MEDIA_PORT'
MEDIA_TOKEN='$MEDIA_TOKEN'
ENVEND
  chmod 600 "$INSTALL_DIR/.env"
fi

case "$DATA_DIR" in /*) ;; *) echo "Base folder must be a full path starting with /" >&2; exit 1;; esac

say "Creating folders"
mkdir -p "$CONFIG_DIR"/{gluetun,qbittorrent,prowlarr,radarr,sonarr,tautulli,portainer,seerr}
mkdir -p "$DATA_DIR"/torrents/{incomplete,radarr,tv-sonarr,sonarr} "$DATA_DIR"/Movies "$DATA_DIR"/TV
if [ -n "$REMOTE_MOUNT" ]; then
  if ! mountpoint -q "$REMOTE_MOUNT"; then
    sudo mount "$REMOTE_MOUNT" || { echo "Warning: $REMOTE_MOUNT is not mounted. Check /etc/fstab." >&2; exit 1; }
  fi
  mkdir -p "$REMOTE_MOUNT/Movies" "$REMOTE_MOUNT/TV"
fi
# Seerr runs as user 1000 inside its container and must own its config folder
sudo chown -R 1000:1000 "$CONFIG_DIR/seerr" 2>/dev/null || chown -R 1000:1000 "$CONFIG_DIR/seerr" 2>/dev/null || true

# --- 3. Compose file (+ override for IPv4-only Prowlarr/FlareSolverr & SMB) -
say "Downloading docker-compose.yml"
curl -fsSL -m 20 "$REPO_RAW/docker-compose.yml" -o "$INSTALL_DIR/docker-compose.yml"

say "Writing docker-compose.override.yml (IPv4-only for Prowlarr/FlareSolverr${REMOTE_MOUNT:+ + SMB offload})"
cat <<'OVREND' > "$INSTALL_DIR/docker-compose.override.yml"
services:
  prowlarr:
    sysctls:
      - net.ipv6.conf.all.disable_ipv6=1
      - net.ipv6.conf.default.disable_ipv6=1
  flaresolverr:
    sysctls:
      - net.ipv6.conf.all.disable_ipv6=1
      - net.ipv6.conf.default.disable_ipv6=1
OVREND

if [ -n "$REMOTE_MOUNT" ]; then
  cat <<OVREND >> "$INSTALL_DIR/docker-compose.override.yml"
  radarr:
    volumes:
      - $REMOTE_MOUNT/Movies:/data/Movies
  sonarr:
    volumes:
      - $REMOTE_MOUNT/TV:/data/TV
OVREND
fi

say "Validating Docker Compose configuration"
$DOCKER compose --project-directory "$INSTALL_DIR" -f "$INSTALL_DIR/docker-compose.yml" -f "$INSTALL_DIR/docker-compose.override.yml" config -q

# --- qBittorrent auto-config (runs on install AND on every re-run/update) ---
QBIT_URL="http://127.0.0.1:8080"
QBIT_PW_FILE="$INSTALL_DIR/.qbit_password"
TRACKER_URL_LIST="https://raw.githubusercontent.com/ngosang/trackerslist/refs/heads/master/trackers_all.txt"
LAST_LOGIN=""
LAST_CODE=""

json_escape() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

qbit_login() { # $1 = password
  local raw
  raw="$(curl -s -m 10 -w $'\n%{http_code}' -c "$COOKIE" -H "Referer: $QBIT_URL" \
    --data-urlencode "username=admin" --data-urlencode "password=$1" \
    "$QBIT_URL/api/v2/auth/login" || true)"
  LAST_CODE="${raw##*$'\n'}"
  LAST_LOGIN="${raw%$'\n'*}"
  # qBittorrent 5.2+ returns HTTP 204 (empty body) on success; <5.2 returns HTTP 200 with "Ok."
  [ "$LAST_CODE" = "204" ] || [ "$LAST_LOGIN" = "Ok." ]
}

is_qbit_banned() {
  case "${LAST_LOGIN,,}" in
    *banned*) return 0 ;;
  esac
  [ "$LAST_CODE" = "403" ]
}

configure_qbittorrent() {
  say "Configuring qBittorrent automatically"
  echo "  checking qBittorrent WebUI..."
  local up=0 code
  for _ in $(seq 1 45); do
    code="$(curl -s -o /dev/null -m 5 -w '%{http_code}' "$QBIT_URL/" || true)"
    case "$code" in 200|401|403) up=1; break;; esac
    sleep 4
  done
  if [ "$up" != 1 ]; then
    echo "qBittorrent isn't up yet (VPN may still be connecting)."
    echo "Re-run the installer in a few minutes to finish this step."
    return 0
  fi

  COOKIE="$(mktemp)"
  local want="" temp="" cur="" ok=0
  if [ -f "$QBIT_PW_FILE" ]; then
    want="$(tr -d '\r\n' < "$QBIT_PW_FILE")"
  fi
  if [ -z "$want" ]; then
    want="$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-14)"
  fi

  echo "  logging into qBittorrent..."
  if qbit_login "$want"; then
    ok=1
  elif ! is_qbit_banned; then
    temp="$($DOCKER logs --tail 200 qbittorrent 2>&1 | grep -i 'temporary password' | tail -1 | sed 's/.*: //' | tr -d '\r' || true)"
    if [ -n "$temp" ] && qbit_login "$temp"; then
      ok=1
    elif ! is_qbit_banned; then
      echo "Couldn't log in automatically (qBittorrent returned: '${LAST_LOGIN:-empty}', HTTP ${LAST_CODE:-none})."
      cur="$(ask_secret 'Enter your current qBittorrent password (or press Enter to skip)')"
      if [ -n "$cur" ]; then
        if qbit_login "$cur"; then
          ok=1
          want="$cur"
        else
          echo "Login with entered password failed (qBittorrent returned: '${LAST_LOGIN:-empty}', HTTP ${LAST_CODE:-none})."
        fi
      fi
    fi
  fi

  if [ "$ok" != 1 ]; then
    if is_qbit_banned; then
      echo "qBittorrent temporarily banned this IP after too many failed logins (${LAST_LOGIN:-HTTP 403})."
      echo "Restart qBittorrent to clear the ban, then re-run this installer:"
      echo "  $DOCKER restart qbittorrent && sleep 20"
    else
      echo "Skipped auto-config. Do it by hand in qBittorrent (Tools -> Options):"
      echo "  Downloads -> Default Save Path = /data/torrents"
      echo "  BitTorrent -> append trackers (see README)"
      echo "  Advanced -> Network Interface = tun0"
    fi
    rm -f "$COOKIE"; return 0
  fi

  echo "  fetching tracker list..."
  local trackers=""
  if curl -fsSL -m 15 "$REPO_RAW/trackers.txt" -o "$INSTALL_DIR/trackers.txt"; then
    trackers="$(sed 's/\r$//' "$INSTALL_DIR/trackers.txt" | sed ':a;N;$!ba;s/\n/\\n/g')"
  else
    echo "  warning: could not fetch trackers.txt (continuing without static tracker list)"
  fi

  # When SMB offload is enabled, stop torrents once seeding limit is reached so Radarr/Sonarr delete the local files
  local seed_json=""
  if [ -n "$REMOTE_MOUNT" ]; then
    local mins="${SEED_MINS:-60}"
    seed_json=",\"max_ratio_enabled\":true,\"max_ratio\":1,\"max_seeding_time_enabled\":true,\"max_seeding_time\":$mins,\"max_ratio_act\":0"
  fi

  echo "  applying qBittorrent preferences..."
  local json code2
  json="{\"save_path\":\"/data/torrents\",\"temp_path_enabled\":true,\"temp_path\":\"/data/torrents/incomplete\",\"excluded_file_names_enabled\":true,\"excluded_file_names\":\"$QBIT_EXCLUDED_FILES\",\"add_trackers_enabled\":true,\"add_trackers\":\"$trackers\",\"add_trackers_from_url_enabled\":true,\"add_trackers_url\":\"$TRACKER_URL_LIST\",\"current_network_interface\":\"tun0\",\"web_ui_password\":\"$(json_escape "$want")\"$seed_json}"
  code2="$(curl -s -m 20 -o /dev/null -w '%{http_code}' -b "$COOKIE" -H "Referer: $QBIT_URL" \
    --data-urlencode "json=$json" "$QBIT_URL/api/v2/app/setPreferences" || true)"
  rm -f "$COOKIE"

  if [ "$code2" = "200" ] || [ "$code2" = "204" ]; then
    ( umask 077; printf '%s' "$want" > "$QBIT_PW_FILE" )
    echo "qBittorrent set up: save path /data/torrents, extension blacklist enabled, trackers added, VPN interface tun0, password saved."
    if [ -n "$REMOTE_MOUNT" ]; then
      echo "  offload seeding limit set: stop after ${SEED_MINS:-60} min (or 1.0 ratio) so Radarr/Sonarr auto-delete local copies."
    fi
  else
    echo "qBittorrent rejected the settings (HTTP $code2). Set them by hand, see README."
  fi
}

# --- *arr auto-config (Root Folders, qBittorrent, Plex/Jellyfin, Prowlarr) -
arr_api_key() { # $1 = app folder name (radarr, sonarr, prowlarr)
  local cfg="$CONFIG_DIR/$1/config.xml"
  for _ in $(seq 1 30); do
    if [ -r "$cfg" ] && grep -q '<ApiKey>' "$cfg"; then
      sed -n 's/.*<ApiKey>\([^<]*\)<\/ApiKey>.*/\1/p' "$cfg" | head -1 | tr -d '\r\n'
      return 0
    fi
    sleep 2
  done
  echo ""
}

arr_wait() { # $1 = port, $2 = api version (v3 or v1), $3 = api key
  for _ in $(seq 1 30); do
    if curl -sf -m 5 -H "X-Api-Key: $3" "http://127.0.0.1:$1/api/$2/system/status" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

configure_arr_app() { # $1=name $2=port $3=root_path $4=cat_field $5=cat_val $6=prio_recent $7=prio_older $8=qbit_pw
  local app="$1" port="$2" root_path="$3" cat_field="$4" cat_val="$5" prio_r="$6" prio_o="$7" qbit_pw="$8"
  local key existing code
  key="$(arr_api_key "$app")"
  if [ -z "$key" ] || ! arr_wait "$port" "v3" "$key"; then
    echo "  $app: not ready yet (skipping; re-run installer later to auto-configure)"
    return 0
  fi

  # 1. Root folder
  existing="$(curl -sf -m 10 -H "X-Api-Key: $key" "http://127.0.0.1:$port/api/v3/rootfolder" || true)"
  if echo "$existing" | grep -Eq "\"path\":[[:space:]]*\"$root_path\""; then
    echo "  $app: root folder $root_path already set"
  else
    code="$(curl -s -m 15 -o /dev/null -w '%{http_code}' -X POST \
      -H "X-Api-Key: $key" -H "Content-Type: application/json" \
      -d "{\"path\":\"$root_path\"}" "http://127.0.0.1:$port/api/v3/rootfolder" || true)"
    [ "$code" = "201" ] || [ "$code" = "200" ] \
      && echo "  $app: added root folder $root_path" \
      || echo "  $app: could not add root folder $root_path (HTTP $code)"
  fi

  # 2. qBittorrent download client (removeCompletedDownloads=true deletes local files after seeding)
  if [ -n "$qbit_pw" ]; then
    existing="$(curl -sf -m 10 -H "X-Api-Key: $key" "http://127.0.0.1:$port/api/v3/downloadclient" || true)"
    if echo "$existing" | grep -Eq '"implementation":[[:space:]]*"QBittorrent"'; then
      echo "  $app: qBittorrent download client already configured"
    else
      local pw_esc payload
      pw_esc="$(json_escape "$qbit_pw")"
      payload="{\"enable\":true,\"protocol\":\"torrent\",\"priority\":1,\"removeCompletedDownloads\":true,\"removeFailedDownloads\":true,\"name\":\"qBittorrent\",\"implementation\":\"QBittorrent\",\"configContract\":\"QBittorrentSettings\",\"fields\":[{\"name\":\"host\",\"value\":\"gluetun\"},{\"name\":\"port\",\"value\":8080},{\"name\":\"useSsl\",\"value\":false},{\"name\":\"urlBase\",\"value\":\"\"},{\"name\":\"username\",\"value\":\"admin\"},{\"name\":\"password\",\"value\":\"$pw_esc\"},{\"name\":\"$cat_field\",\"value\":\"$cat_val\"},{\"name\":\"$prio_r\",\"value\":0},{\"name\":\"$prio_o\",\"value\":0},{\"name\":\"initialState\",\"value\":0},{\"name\":\"sequentialOrder\",\"value\":false},{\"name\":\"firstAndLast\",\"value\":false},{\"name\":\"contentLayout\",\"value\":0}]}"
      code="$(curl -s -m 15 -o /dev/null -w '%{http_code}' -X POST \
        -H "X-Api-Key: $key" -H "Content-Type: application/json" \
        -d "$payload" "http://127.0.0.1:$port/api/v3/downloadclient" || true)"
      [ "$code" = "201" ] || [ "$code" = "200" ] \
        && echo "  $app: added qBittorrent download client (category: $cat_val)" \
        || echo "  $app: could not add qBittorrent client (HTTP $code)"
    fi
  fi

  # 3. Plex or Jellyfin notification (optional)
  if [ -n "$MEDIA_SERVER" ] && [ -n "$MEDIA_HOST" ] && [ -n "$MEDIA_TOKEN" ]; then
    existing="$(curl -sf -m 10 -H "X-Api-Key: $key" "http://127.0.0.1:$port/api/v3/notification" || true)"
    local tok_esc notify_payload
    tok_esc="$(json_escape "$MEDIA_TOKEN")"
    if [ "$MEDIA_SERVER" = "plex" ]; then
      if echo "$existing" | grep -Eq '"implementation":[[:space:]]*"PlexServer"'; then
        echo "  $app: Plex notification already configured"
      else
        notify_payload="{\"onDownload\":true,\"onUpgrade\":true,\"onRename\":true,\"name\":\"Plex\",\"implementation\":\"PlexServer\",\"configContract\":\"PlexServerSettings\",\"tags\":[],\"fields\":[{\"name\":\"host\",\"value\":\"$MEDIA_HOST\"},{\"name\":\"port\",\"value\":${MEDIA_PORT:-32400}},{\"name\":\"useSsl\",\"value\":false},{\"name\":\"authToken\",\"value\":\"$tok_esc\"},{\"name\":\"updateLibrary\",\"value\":true},{\"name\":\"mapFrom\",\"value\":\"\"},{\"name\":\"mapTo\",\"value\":\"\"}]}"
        code="$(curl -s -m 15 -o /dev/null -w '%{http_code}' -X POST \
          -H "X-Api-Key: $key" -H "Content-Type: application/json" \
          -d "$notify_payload" "http://127.0.0.1:$port/api/v3/notification" || true)"
        [ "$code" = "201" ] || [ "$code" = "200" ] \
          && echo "  $app: connected Plex ($MEDIA_HOST:${MEDIA_PORT:-32400})" \
          || echo "  $app: could not connect Plex (HTTP $code — check IP/token and ensure libraries exist)"
      fi
    elif [ "$MEDIA_SERVER" = "jellyfin" ]; then
      if echo "$existing" | grep -Eq '"implementation":[[:space:]]*"MediaBrowser"'; then
        echo "  $app: Jellyfin notification already configured"
      else
        notify_payload="{\"onDownload\":true,\"onUpgrade\":true,\"onRename\":true,\"name\":\"Jellyfin\",\"implementation\":\"MediaBrowser\",\"configContract\":\"MediaBrowserSettings\",\"tags\":[],\"fields\":[{\"name\":\"host\",\"value\":\"$MEDIA_HOST\"},{\"name\":\"port\",\"value\":${MEDIA_PORT:-8096}},{\"name\":\"useSsl\",\"value\":false},{\"name\":\"apiKey\",\"value\":\"$tok_esc\"},{\"name\":\"notify\",\"value\":true},{\"name\":\"updateLibrary\",\"value\":true}]}"
        code="$(curl -s -m 15 -o /dev/null -w '%{http_code}' -X POST \
          -H "X-Api-Key: $key" -H "Content-Type: application/json" \
          -d "$notify_payload" "http://127.0.0.1:$port/api/v3/notification" || true)"
        [ "$code" = "201" ] || [ "$code" = "200" ] \
          && echo "  $app: connected Jellyfin ($MEDIA_HOST:${MEDIA_PORT:-8096})" \
          || echo "  $app: could not connect Jellyfin (HTTP $code — check IP/API key)"
      fi
    fi
  fi
}

configure_prowlarr() {
  local pkey rkey skey existing code tag_json tag_id
  pkey="$(arr_api_key "prowlarr")"
  if [ -z "$pkey" ] || ! arr_wait 9696 "v1" "$pkey"; then
    echo "  prowlarr: not ready yet (skipping; re-run installer later to auto-configure)"
    return 0
  fi

  # 1. FlareSolverr proxy
  existing="$(curl -sf -m 10 -H "X-Api-Key: $pkey" "http://127.0.0.1:9696/api/v1/indexerProxy" || true)"
  if echo "$existing" | grep -Eq '"implementation":[[:space:]]*"FlareSolverr"'; then
    echo "  prowlarr: FlareSolverr already configured"
  else
    curl -s -m 10 -o /dev/null -X POST -H "X-Api-Key: $pkey" -H "Content-Type: application/json" \
      -d '{"label":"flaresolverr"}' "http://127.0.0.1:9696/api/v1/tag" || true
    tag_json="$(curl -sf -m 10 -H "X-Api-Key: $pkey" "http://127.0.0.1:9696/api/v1/tag" | tr -d ' \n\r\t' || true)"
    tag_id="$(echo "$tag_json" | grep -o '{"label":"flaresolverr","id":[0-9]*}' | grep -o '[0-9]*' | head -1 || true)"
    if [ -z "$tag_id" ]; then
      tag_id="$(echo "$tag_json" | grep -o '{"id":[0-9]*,"label":"flaresolverr"}' | grep -o '[0-9]*' | head -1 || true)"
    fi
    local tags_json="[]"
    if [ -n "$tag_id" ]; then
      tags_json="[$tag_id]"
    fi
    code="$(curl -s -m 15 -o /dev/null -w '%{http_code}' -X POST \
      -H "X-Api-Key: $pkey" -H "Content-Type: application/json" \
      -d "{\"name\":\"FlareSolverr\",\"implementation\":\"FlareSolverr\",\"configContract\":\"FlareSolverrSettings\",\"tags\":$tags_json,\"fields\":[{\"name\":\"host\",\"value\":\"http://flaresolverr:8191/\"},{\"name\":\"requestTimeout\",\"value\":60}]}" \
      "http://127.0.0.1:9696/api/v1/indexerProxy" || true)"
    [ "$code" = "201" ] || [ "$code" = "200" ] \
      && echo "  prowlarr: added FlareSolverr proxy (tag: flaresolverr)" \
      || echo "  prowlarr: could not add FlareSolverr (HTTP $code)"
  fi

  # 2. Connect Radarr & Sonarr
  existing="$(curl -sf -m 10 -H "X-Api-Key: $pkey" "http://127.0.0.1:9696/api/v1/applications" || true)"
  rkey="$(arr_api_key "radarr")"
  if [ -n "$rkey" ]; then
    if echo "$existing" | grep -Eq '"implementation":[[:space:]]*"Radarr"'; then
      echo "  prowlarr: Radarr app already connected"
    else
      code="$(curl -s -m 15 -o /dev/null -w '%{http_code}' -X POST \
        -H "X-Api-Key: $pkey" -H "Content-Type: application/json" \
        -d "{\"syncLevel\":\"fullSync\",\"name\":\"Radarr\",\"implementation\":\"Radarr\",\"configContract\":\"RadarrSettings\",\"tags\":[],\"fields\":[{\"name\":\"prowlarrUrl\",\"value\":\"http://prowlarr:9696\"},{\"name\":\"baseUrl\",\"value\":\"http://radarr:7878\"},{\"name\":\"apiKey\",\"value\":\"$rkey\"},{\"name\":\"syncCategories\",\"value\":[2000,2010,2020,2030,2040,2045,2050,2060,2070,2080]}]}" \
        "http://127.0.0.1:9696/api/v1/applications" || true)"
      [ "$code" = "201" ] || [ "$code" = "200" ] \
        && echo "  prowlarr: connected Radarr" \
        || echo "  prowlarr: could not connect Radarr (HTTP $code)"
    fi
  fi

  skey="$(arr_api_key "sonarr")"
  if [ -n "$skey" ]; then
    if echo "$existing" | grep -Eq '"implementation":[[:space:]]*"Sonarr"'; then
      echo "  prowlarr: Sonarr app already connected"
    else
      code="$(curl -s -m 15 -o /dev/null -w '%{http_code}' -X POST \
        -H "X-Api-Key: $pkey" -H "Content-Type: application/json" \
        -d "{\"syncLevel\":\"fullSync\",\"name\":\"Sonarr\",\"implementation\":\"Sonarr\",\"configContract\":\"SonarrSettings\",\"tags\":[],\"fields\":[{\"name\":\"prowlarrUrl\",\"value\":\"http://prowlarr:9696\"},{\"name\":\"baseUrl\",\"value\":\"http://sonarr:8989\"},{\"name\":\"apiKey\",\"value\":\"$skey\"},{\"name\":\"syncCategories\",\"value\":[5000,5010,5020,5030,5040,5045,5050,5060,5070,5080]}]}" \
        "http://127.0.0.1:9696/api/v1/applications" || true)"
      [ "$code" = "201" ] || [ "$code" = "200" ] \
        && echo "  prowlarr: connected Sonarr" \
        || echo "  prowlarr: could not connect Sonarr (HTTP $code)"
    fi
  fi
}

configure_arr_stack() {
  say "Configuring Radarr, Sonarr, and Prowlarr automatically"
  local qbit_pw=""
  if [ -f "$QBIT_PW_FILE" ]; then
    qbit_pw="$(tr -d '\r\n' < "$QBIT_PW_FILE")"
  fi
  configure_arr_app "radarr" 7878 "/data/Movies" "movieCategory" "radarr" "recentMoviePriority" "olderMoviePriority" "$qbit_pw"
  configure_arr_app "sonarr" 8989 "/data/TV" "tvCategory" "tv-sonarr" "recentTvPriority" "olderTvPriority" "$qbit_pw"
  configure_prowlarr
}

# --- 5. Start --------------------------------------------------------------
say "Starting containers (first pull can take a few minutes)"
cd "$INSTALL_DIR"
if [ "$UPDATING" = 1 ]; then say "Updating container images"; $DOCKER compose pull; fi
$DOCKER compose up -d
if [ -n "$REMOTE_MOUNT" ]; then
  $DOCKER compose up -d --force-recreate radarr sonarr
fi

say "Waiting for VPN to connect..."
for i in $(seq 1 30); do
  STATUS="$($DOCKER inspect -f '{{.State.Health.Status}}' gluetun 2>/dev/null || echo unknown)"
  [ "$STATUS" = "healthy" ] && break
  sleep 4
done
if [ "$STATUS" != "healthy" ]; then
  echo "VPN is not healthy yet (status: $STATUS). qBittorrent stays OFF until it is."
  echo "Check: docker logs gluetun   (wrong PIA login or region is the usual cause)"
fi

if [ "$STATUS" = "healthy" ]; then configure_qbittorrent; else echo "Skipping qBittorrent auto-config because the VPN isn't up. Fix the VPN, then re-run this installer."; fi
configure_arr_stack

QBIT_SHOW="$(cat "$QBIT_PW_FILE" 2>/dev/null || true)"

IP="$(hostname -I 2>/dev/null | awk '{print $1}')"; IP="${IP:-localhost}"
say "Done! Open these in your browser:"
cat <<DONEEND
  qBittorrent : http://$IP:8080   login: admin / ${QBIT_SHOW:-see README}
  Seerr       : http://$IP:5055   (movie/show requests for Plex/Jellyfin)
  Prowlarr    : http://$IP:9696
  FlareSolverr: http://$IP:8191   (no UI; used by Prowlarr)
  Radarr      : http://$IP:7878
  Sonarr      : http://$IP:8989
  Tautulli    : http://$IP:8181
  Portainer   : https://$IP:9443

qBittorrent password is saved in: $QBIT_PW_FILE
Config + .env: $INSTALL_DIR
Local downloads: $DATA_DIR
${REMOTE_MOUNT:+Remote SMB library: $REMOTE_MOUNT (auto-offload enabled, seeding limit: ${SEED_MINS:-60} min)}
To change anything: edit $INSTALL_DIR/.env or docker-compose.yml, then:
  cd $INSTALL_DIR && docker compose up -d
To reconfigure SMB or Plex/Jellyfin later, re-run with --setup-smb or --setup-media.
DONEEND
