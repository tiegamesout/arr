# arr-stack (PIA + killswitch)

One-command installer for: **gluetun (PIA VPN), qBittorrent, FlareSolverr, Seerr (Plex requests), Prowlarr, Radarr, Sonarr, Tautulli, Portainer** (Docker).

## VPN killswitch (how it works)

- qBittorrent has **no network of its own**. It runs inside gluetun's network, so it can only ever talk through the PIA tunnel.
- gluetun's firewall blocks everything if the tunnel drops (built-in killswitch).
- qBittorrent **won't start until gluetun is healthy** (`depends_on: service_healthy`).
- A small `vpn-watchdog` container checks every 5 seconds: VPN unhealthy -> it **stops qBittorrent**. VPN healthy again -> it **starts it back up** (and restarts it if gluetun itself restarted).
- Because of the watchdog, you can't manually keep qBittorrent stopped while the VPN is up. To stop it for good, run `docker stop vpn-watchdog qbittorrent`.

You need an active PIA subscription. Your PIA username looks like `p1234567` (not your email).

## Install

On a Linux box (Ubuntu/Debian/Raspberry Pi OS, etc.):

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/tiegamesout/arr/main/install.sh)
```

The script installs Docker if needed, asks for your timezone + PIA login/region, then starts everything.

## Ports

| App         | URL                      |
|-------------|--------------------------|
| qBittorrent | http://SERVER_IP:8080    |
| Seerr       | http://SERVER_IP:5055    |
| Prowlarr    | http://SERVER_IP:9696    |
| FlareSolverr | http://SERVER_IP:8191   |
| Radarr      | http://SERVER_IP:7878    |
| Sonarr      | http://SERVER_IP:8989    |
| Tautulli    | http://SERVER_IP:8181    |
| Portainer   | https://SERVER_IP:9443   |

## Folder layout

The installer asks where to put everything (default `~/data`). Inside that base folder it creates:

```
<base>/torrents    <- qBittorrent downloads
<base>/Movies      <- Radarr library (Plex points here)
<base>/TV          <- Sonarr library (Plex points here)
~/arr-stack/config/...   <- each app's settings
```

Example: choose `/mnt/media` and you get `/mnt/media/Movies` and `/mnt/media/TV`.
Inside the containers the same folders show up as `/data/torrents`, `/data/Movies` and `/data/TV`, so always use those `/data/...` paths inside the apps.
Keep all three under ONE base folder (one drive). That lets Radarr/Sonarr use hardlinks, so finished downloads are instantly "moved" without copying and you can keep seeding.

## After install (inside each app)

1. **qBittorrent**: the username is `admin` and the password is a random temporary one. Get it with:
   ```bash
   docker logs qbittorrent 2>&1 | grep -i password
   ```
   Open `http://SERVER_IP:8080`, log in with `admin` and that password, then go to Tools -> Options -> WebUI -> Authentication and **set your own password right away**. Otherwise it generates a new temporary password every restart (including whenever the VPN drops and the watchdog restarts it).
   (If the command prints nothing, qBittorrent hasn't started yet. It stays off until the VPN is healthy. Check `docker ps` for `gluetun` showing `healthy`.)
   **Better peers/speeds (recommended):** Tools -> Options -> BitTorrent, then scroll down and tick both:
   - **Automatically append these trackers to new downloads**: open [`trackers.txt`](trackers.txt), copy everything, and paste it into the box (one tracker per line).
   - **Automatically append trackers from URL to new downloads**: paste this URL:
     ```
     https://raw.githubusercontent.com/ngosang/trackerslist/refs/heads/master/trackers_all.txt
     ```
   Click Apply/Save. This only affects new downloads.
   Set default save path to `/data/torrents`. Extra safety layer: Tools -> Options -> Advanced -> Network Interface -> `tun0`.
   (If you turned on PIA port forwarding, check `docker logs gluetun` for the forwarded port and set it under Options -> Connection.)
2. **Radarr / Sonarr**: Settings -> Media Management -> add root folders `/data/Movies` (Radarr) and `/data/TV` (Sonarr).
   Settings -> Download Clients -> add qBittorrent with host `gluetun` and port `8080`.
3. **Prowlarr**: Settings -> Indexers -> add a FlareSolverr proxy (type FlareSolverr, host `http://flaresolverr:8191`) and give it a tag, e.g. `flaresolverr`. Add that same tag to any indexer that hits Cloudflare. Then add your indexers, then Settings -> Apps -> connect Radarr and Sonarr
   (use `http://radarr:7878` and `http://sonarr:8989` with their API keys).
4. **Seerr** (Overseerr's successor; Overseerr and Jellyseerr merged into it): open it, choose **Plex**, sign in, then add Radarr (`radarr`, port `7878`) and Sonarr (`sonarr`, port `8989`) with their API keys and root folders.
5. **Tautulli**: point it at your Plex server (Tautulli only monitors Plex; it doesn't include Plex itself).

## Changing things

Edit `~/arr-stack/.env` (VPN, paths, timezone) or `docker-compose.yml`, then:

```bash
cd ~/arr-stack && docker compose up -d
```

Update everything: `docker compose pull && docker compose up -d`

## Check the VPN and killswitch

```bash
docker exec qbittorrent curl -s ifconfig.me   # should show a PIA IP, not your home IP
docker logs -f vpn-watchdog                    # shows stop/start events
docker stop gluetun                            # test: qbittorrent should stop within ~5s
```

Wrong region name or login? `docker logs gluetun` will say. Region names: https://github.com/qdm12/gluetun-wiki/blob/main/setup/providers/private-internet-access.md
