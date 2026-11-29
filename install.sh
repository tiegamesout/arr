#!/usr/bin/env bash
# One-shot installer for the *arr stack (PIA VPN killswitch edition):
# gluetun, qBittorrent, vpn-watchdog, FlareSolverr, Seerr, Prowlarr, Radarr, Sonarr, Tautulli, Portainer
set -euo pipefail

REPO_RAW="https://raw.githubusercontent.com/tiegamesout/arr/main"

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
mkdir -p "$DATA_DIR"/torrents "$DATA_DIR"/Movies "$DATA_DIR"/TV
# Seerr runs as user 1000 inside its container and must own its config folder
sudo chown -R 1000:1000 "$CONFIG_DIR/seerr" 2>/dev/null || chown -R 1000:1000 "$CONFIG_DIR/seerr" 2>/dev/null || true

# --- 3. Compose file -------------------------------------------------------
say "Downloading docker-compose.yml"
curl -fsSL "$REPO_RAW/docker-compose.yml" -o "$INSTALL_DIR/docker-compose.yml"

# --- 4. .env ---------------------------------------------------------------
if [ -f "$INSTALL_DIR/.env" ]; then
  say ".env already exists, keeping it"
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

# --- 5. Start --------------------------------------------------------------
say "Starting containers (first pull can take a few minutes)"
cd "$INSTALL_DIR"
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

IP="$(hostname -I 2>/dev/null | awk '{print $1}')"; IP="${IP:-localhost}"
say "Done! Open these in your browser:"
cat <<DONEEND
  qBittorrent : http://$IP:8080   (temp password: docker logs qbittorrent)
  Seerr       : http://$IP:5055   (movie/show requests for Plex)
  Prowlarr    : http://$IP:9696
  FlareSolverr: http://$IP:8191   (no UI; used by Prowlarr)
  Radarr      : http://$IP:7878
  Sonarr      : http://$IP:8989
  Tautulli    : http://$IP:8181
  Portainer   : https://$IP:9443

Config + .env: $INSTALL_DIR
Downloads/media: $DATA_DIR
To change anything: edit $INSTALL_DIR/.env or docker-compose.yml, then:
  cd $INSTALL_DIR && docker compose up -d
DONEEND
