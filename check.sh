#!/usr/bin/env bash
# Health check for the arr stack. Read-only: changes nothing.
# Usage: bash <(curl -fsSL https://raw.githubusercontent.com/tiegamesout/arr/main/check.sh)
set -uo pipefail

INSTALL_DIR="${INSTALL_DIR:-$HOME/arr-stack}"
CONFIG_DIR="$INSTALL_DIR/config"
QBIT_URL="http://127.0.0.1:8080"
PW_FILE="$INSTALL_DIR/.qbit_password"

DOCKER="docker"
docker info >/dev/null 2>&1 || DOCKER="sudo docker"

REMOTE_MOUNT=""
if [ -f "$INSTALL_DIR/.env" ]; then
  REMOTE_MOUNT="$(grep '^REMOTE_MOUNT=' "$INSTALL_DIR/.env" | cut -d= -f2- | tr -d "'" || true)"
fi

PASS=0; FAIL=0
ok()   { printf '  \033[1;32mPASS\033[0m  %s\n' "$*"; PASS=$((PASS+1)); }
bad()  { printf '  \033[1;31mFAIL\033[0m  %s\n' "$*"; FAIL=$((FAIL+1)); }
head_() { printf '\n\033[1;36m== %s\033[0m\n' "$*"; }

# ---------------------------------------------------------------- containers
head_ "Containers"
for c in gluetun qbittorrent vpn-watchdog radarr sonarr prowlarr flaresolverr seerr tautulli portainer; do
  state="$($DOCKER inspect -f '{{.State.Status}}' "$c" 2>/dev/null || echo missing)"
  if [ "$c" = "gluetun" ]; then
    health="$($DOCKER inspect -f '{{.State.Health.Status}}' gluetun 2>/dev/null || echo none)"
    [ "$health" = "healthy" ] && ok "gluetun is healthy (VPN connected)" || bad "gluetun is '$health' (VPN NOT connected, check: docker logs gluetun)"
  else
    [ "$state" = "running" ] && ok "$c is running" || bad "$c is '$state'"
  fi
done

# ---------------------------------------------------------------- VPN
head_ "VPN / killswitch"
HOME_IP="$(curl -s -m 8 ifconfig.me || true)"
VPN_IP="$($DOCKER exec qbittorrent curl -s -m 10 ifconfig.me 2>/dev/null || true)"
echo "  home IP: ${HOME_IP:-unknown}   qBittorrent IP: ${VPN_IP:-none}"
if [ -z "$VPN_IP" ]; then
  bad "qBittorrent has no internet (expected if VPN is down; killswitch working, otherwise check gluetun)"
elif [ "$VPN_IP" = "$HOME_IP" ]; then
  bad "qBittorrent is using your HOME IP. VPN is NOT protecting it!"
else
  ok "qBittorrent IP differs from home IP (traffic goes through the VPN)"
fi

# ---------------------------------------------------------------- IPv4-only (Prowlarr + FlareSolverr)
head_ "Prowlarr / FlareSolverr IPv4-only"
for c in prowlarr flaresolverr; do
  v6="$($DOCKER exec "$c" cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo unknown)"
  if [ "$v6" = "1" ]; then
    ok "$c has IPv6 disabled (IPv4-only)"
  else
    bad "$c still has IPv6 enabled (disable_ipv6='$v6'; re-run install.sh to apply IPv4-only override)"
  fi
done

# ---------------------------------------------------------------- SMB offload (if enabled)
if [ -n "$REMOTE_MOUNT" ]; then
  head_ "Remote SMB offload"
  if mountpoint -q "$REMOTE_MOUNT"; then
    ok "SMB share is mounted at $REMOTE_MOUNT"
  else
    bad "SMB share is NOT mounted at $REMOTE_MOUNT (check: sudo mount -a)"
  fi
fi

# ---------------------------------------------------------------- folders
head_ "Folders as the apps see them"
for c in qbittorrent radarr sonarr; do
  listing="$($DOCKER exec "$c" ls /data 2>/dev/null | tr '\n' ' ')"
  case "$listing" in
    *Movies*TV*torrents*|*Movies*torrents*TV*|*TV*Movies*torrents*|*TV*torrents*Movies*|*torrents*Movies*TV*|*torrents*TV*Movies*)
      ok "$c sees /data: $listing" ;;
    *) bad "$c sees /data as: '${listing:-nothing}' (want Movies, TV, torrents)" ;;
  esac
done
for c in radarr sonarr qbittorrent; do
  $DOCKER exec "$c" sh -c 'touch /data/torrents/.writetest && rm /data/torrents/.writetest' 2>/dev/null \
    && ok "$c can write to /data/torrents" || bad "$c can NOT write to /data/torrents (permissions: sudo chown -R 1000:1000 <your data folder>)"
done
$DOCKER exec radarr sh -c 'touch /data/Movies/.writetest && rm /data/Movies/.writetest' 2>/dev/null \
  && ok "radarr can write to /data/Movies" || bad "radarr can NOT write to /data/Movies"
$DOCKER exec sonarr sh -c 'touch /data/TV/.writetest && rm /data/TV/.writetest' 2>/dev/null \
  && ok "sonarr can write to /data/TV" || bad "sonarr can NOT write to /data/TV"

# ---------------------------------------------------------------- qbittorrent settings
head_ "qBittorrent settings"
COOKIE="$(mktemp)"
LAST_LOGIN=""
LAST_CODE=""

try_qbit_login() {
  local pw="$1" raw
  raw="$(curl -s -m 10 -w $'\n%{http_code}' -c "$COOKIE" -H "Referer: $QBIT_URL" \
    --data-urlencode "username=admin" --data-urlencode "password=$pw" \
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

PW=""
LOGGED_IN=0
if [ -f "$PW_FILE" ]; then
  PW="$(tr -d '\r\n' < "$PW_FILE")"
fi

if [ -n "$PW" ]; then
  if try_qbit_login "$PW"; then
    LOGGED_IN=1
  elif ! is_qbit_banned; then
    echo "  (saved password at $PW_FILE failed: '${LAST_LOGIN:-empty}', HTTP ${LAST_CODE:-none})"
    read -r -s -p "  Enter your qBittorrent password: " PW </dev/tty || true; echo
    [ -n "$PW" ] && try_qbit_login "$PW" && LOGGED_IN=1
  fi
else
  echo "  (no saved password at $PW_FILE)"
  read -r -s -p "  Enter your qBittorrent password: " PW </dev/tty || true; echo
  [ -n "$PW" ] && try_qbit_login "$PW" && LOGGED_IN=1
fi

if [ "$LOGGED_IN" != 1 ]; then
  if is_qbit_banned; then
    bad "qBittorrent temporarily banned this IP (${LAST_LOGIN:-HTTP 403}). Run: sudo docker restart qbittorrent"
  else
    bad "could not log in to qBittorrent (response: '${LAST_LOGIN:-empty}', HTTP ${LAST_CODE:-none}). Skipping setting checks."
  fi
else
  ok "logged in to qBittorrent"
  prefs="$(curl -s -m 15 -b "$COOKIE" -H "Referer: $QBIT_URL" "$QBIT_URL/api/v2/app/preferences")"
  val() { echo "$prefs" | grep -Eo "\"$1\":[[:space:]]*[^,}]*" | head -1 | cut -d: -f2- | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | tr -d '"'; }

  sp="$(val save_path)"
  case "$sp" in /data/torrents*) ok "default save path = $sp" ;; *) bad "default save path = '$sp' (want /data/torrents)" ;; esac
  [ "$(val temp_path_enabled)" = "true" ] && ok "incomplete folder enabled: $(val temp_path)" || bad "incomplete folder not enabled (want /data/torrents/incomplete)"
  iface="$(val current_network_interface)"
  [ "$iface" = "tun0" ] && ok "network interface = tun0" || bad "network interface = '${iface:-any}' (want tun0)"
  [ "$(val excluded_file_names_enabled)" = "true" ] && ok "file extension blacklist is ON" || bad "file extension blacklist is OFF (re-run install.sh)"
  [ "$(val add_trackers_enabled)" = "true" ] && ok "auto-append trackers is ON" || bad "auto-append trackers is OFF"
  [ "$(val add_trackers_from_url_enabled)" = "true" ] && ok "auto-append trackers from URL is ON" || bad "auto-append trackers from URL is OFF (or your qBittorrent is too old for it)"

  if [ -n "$REMOTE_MOUNT" ]; then
    act="$(val max_ratio_act)"
    if [ "$(val max_seeding_time_enabled)" = "true" ] && [ "$act" = "0" ]; then
      ok "seeding limit pauses torrent after $(val max_seeding_time) min (Radarr/Sonarr can auto-delete)"
    else
      bad "seeding limit not set to pause (max_seeding_time_enabled=$(val max_seeding_time_enabled), max_ratio_act=$act; want true / 0)"
    fi
  fi

  cats="$(curl -s -m 15 -b "$COOKIE" -H "Referer: $QBIT_URL" "$QBIT_URL/api/v2/torrents/categories")"
  if echo "$cats" | grep -q '/downloads'; then
    bad "a category still points at /downloads (right-click the category -> Edit -> clear the save path)"
  else
    ok "no category points at /downloads"
  fi
  old="$(curl -s -m 15 -b "$COOKIE" -H "Referer: $QBIT_URL" "$QBIT_URL/api/v2/torrents/info" | grep -Eo '"save_path":[[:space:]]*"/downloads[^"]*"' | sort -u | head -3)"
  if [ -n "$old" ]; then
    bad "some existing torrents are still saved under /downloads (right-click -> Set location -> /data/torrents)"
  else
    ok "no existing torrents are saved under /downloads"
  fi
fi
rm -f "$COOKIE"

# ---------------------------------------------------------------- Radarr / Sonarr settings
head_ "Radarr & Sonarr settings"
check_arr() { # $1=name $2=port $3=expected_root
  local app="$1" port="$2" root="$3" cfg="$CONFIG_DIR/$1/config.xml" key rf dc
  if [ ! -r "$cfg" ]; then
    bad "$app config.xml not readable at $cfg"
    return
  fi
  key="$(sed -n 's/.*<ApiKey>\([^<]*\)<\/ApiKey>.*/\1/p' "$cfg" | head -1 | tr -d '\r\n')"
  if [ -z "$key" ]; then
    bad "$app API key not found in $cfg"
    return
  fi
  rf="$(curl -sf -m 10 -H "X-Api-Key: $key" "http://127.0.0.1:$port/api/v3/rootfolder" || true)"
  if echo "$rf" | grep -Eq "\"path\":[[:space:]]*\"$root\""; then
    ok "$app root folder = $root"
  else
    bad "$app missing root folder $root"
  fi
  dc="$(curl -sf -m 10 -H "X-Api-Key: $key" "http://127.0.0.1:$port/api/v3/downloadclient" || true)"
  if echo "$dc" | grep -Eq '"implementation":[[:space:]]*"QBittorrent"'; then
    ok "$app has qBittorrent download client"
    if echo "$dc" | grep -Eq '"removeCompletedDownloads":[[:space:]]*true'; then
      ok "$app Remove Completed downloads is ON"
    else
      bad "$app Remove Completed downloads is OFF (Settings -> Download Clients -> qBittorrent)"
    fi
  else
    bad "$app has no qBittorrent download client configured"
  fi
}

check_arr "radarr" 7878 "/data/Movies"
check_arr "sonarr" 8989 "/data/TV"

# ---------------------------------------------------------------- summary
head_ "Result"
echo "  $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] && echo "  All good. Stack is ready." \
  || echo "  Paste this whole output back to get help with the FAIL lines."
