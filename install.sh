#!/usr/bin/env bash
# One-shot installer for the *arr stack (PIA VPN killswitch edition):
# gluetun, qBittorrent, vpn-watchdog, FlareSolverr, Seerr, Prowlarr, Radarr, Sonarr, Tautulli, Portainer
set -euo pipefail

REPO_RAW="https://raw.githubusercontent.com/tiegamesout/arr/main"

UPDATING=0
INSTALL_DIR="${INSTALL_DIR:-$HOME/arr-stack}"
CONFIG_DIR="$INSTALL_DIR/config"
DATA_DIR="${DATA_DIR:-$HOME/data}"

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

# --- 2. Folders ------------------------------------------------------------
mkdir -p "$INSTALL_DIR"
if [ -f "$INSTALL_DIR/.env" ]; then
  DATA_DIR="$(grep '^DATA_DIR=' "$INSTALL_DIR/.env" | cut -d= -f2-)"
else
  say "Where should downloads and media go?"
  echo "Movies, TV and torrents folders will be created inside the path you choose."
  DATA_DIR="$(ask 'Base folder' "$DATA_DIR")"
  DATA_DIR="${DATA_DIR/#\~/$HOME}"   # allow ~/something
  DATA_DIR="${DATA_DIR%/}"
fi
case "$DATA_DIR" in /*) ;; *) echo "Base folder must be a full path starting with /" >&2; exit 1;; esac

say "Creating folders"
mkdir -p "$CONFIG_DIR"/{gluetun,qbittorrent,prowlarr,radarr,sonarr,tautulli,portainer,seerr}
mkdir -p "$DATA_DIR"/torrents/{incomplete,radarr,tv-sonarr,sonarr} "$DATA_DIR"/Movies "$DATA_DIR"/TV
# Seerr runs as user 1000 inside its container and must own its config folder
sudo chown -R 1000:1000 "$CONFIG_DIR/seerr" 2>/dev/null || chown -R 1000:1000 "$CONFIG_DIR/seerr" 2>/dev/null || true

# --- 3. Compose file -------------------------------------------------------
say "Downloading docker-compose.yml"
curl -fsSL "$REPO_RAW/docker-compose.yml" -o "$INSTALL_DIR/docker-compose.yml"

# --- 4. .env ---------------------------------------------------------------
if [ -f "$INSTALL_DIR/.env" ]; then
  say ".env already exists, keeping it (update mode)"
  UPDATING=1
else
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

  cat > "$INSTALL_DIR/.env" <<ENVEND
# ---- General ----
PUID=$(id -u)
PGID=$(id -g)
TZ=$TZ_VAL
CONFIG_DIR=$CONFIG_DIR
DATA_DIR=$DATA_DIR

# ---- PIA VPN (gluetun) ----
PIA_USER='$PIA_USER'
PIA_PASSWORD='$PIA_PASSWORD'
PIA_REGION=$PIA_REGION
PIA_PORT_FORWARDING=$PIA_PF
LAN_SUBNETS=$LAN_SUBNETS
ENVEND
  chmod 600 "$INSTALL_DIR/.env"
fi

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
  [ -f "$QBIT_PW_FILE" ] && want="$(tr -d '\r\n' < "$QBIT_PW_FILE")"
  [ -z "$want" ] && want="$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-14)"
  temp="$($DOCKER logs qbittorrent 2>&1 | grep -i 'temporary password' | tail -1 | sed 's/.*: //' | tr -d '\r' || true)"

  if qbit_login "$want"; then
    ok=1
  elif ! is_qbit_banned && [ -n "$temp" ] && qbit_login "$temp"; then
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

  local trackers=""
  if curl -fsSL "$REPO_RAW/trackers.txt" -o "$INSTALL_DIR/trackers.txt"; then
    trackers="$(sed 's/\r$//' "$INSTALL_DIR/trackers.txt" | sed ':a;N;$!ba;s/\n/\\n/g')"
  fi

  local json code2
  json="{\"save_path\":\"/data/torrents\",\"temp_path_enabled\":true,\"temp_path\":\"/data/torrents/incomplete\",\"add_trackers_enabled\":true,\"add_trackers\":\"$trackers\",\"add_trackers_from_url_enabled\":true,\"add_trackers_url\":\"$TRACKER_URL_LIST\",\"current_network_interface\":\"tun0\",\"web_ui_password\":\"$(json_escape "$want")\"}"
  code2="$(curl -s -m 30 -o /dev/null -w '%{http_code}' -b "$COOKIE" -H "Referer: $QBIT_URL" \
    --data-urlencode "json=$json" "$QBIT_URL/api/v2/app/setPreferences" || true)"
  rm -f "$COOKIE"

  if [ "$code2" = "200" ]; then
    ( umask 077; printf '%s' "$want" > "$QBIT_PW_FILE" )
    echo "qBittorrent set up: save path /data/torrents, trackers added, VPN interface tun0, password saved."
  else
    echo "qBittorrent rejected the settings (HTTP $code2). Set them by hand, see README."
  fi
}

# --- 5. Start --------------------------------------------------------------
say "Starting containers (first pull can take a few minutes)"
cd "$INSTALL_DIR"
if [ "$UPDATING" = 1 ]; then say "Updating container images"; $DOCKER compose pull; fi
$DOCKER compose up -d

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

QBIT_SHOW="$(cat "$QBIT_PW_FILE" 2>/dev/null || true)"

IP="$(hostname -I 2>/dev/null | awk '{print $1}')"; IP="${IP:-localhost}"
say "Done! Open these in your browser:"
cat <<DONEEND
  qBittorrent : http://$IP:8080   login: admin / ${QBIT_SHOW:-see README}
  Seerr       : http://$IP:5055   (movie/show requests for Plex)
  Prowlarr    : http://$IP:9696
  FlareSolverr: http://$IP:8191   (no UI; used by Prowlarr)
  Radarr      : http://$IP:7878
  Sonarr      : http://$IP:8989
  Tautulli    : http://$IP:8181
  Portainer   : https://$IP:9443

qBittorrent password is saved in: $QBIT_PW_FILE
Config + .env: $INSTALL_DIR
Downloads/media: $DATA_DIR
To change anything: edit $INSTALL_DIR/.env or docker-compose.yml, then:
  cd $INSTALL_DIR && docker compose up -d
DONEEND
