<div align="center">

# `arr-stack`

**One-command Docker media automation stack behind a PIA VPN & 4-layer killswitch.**

[![Docker](https://img.shields.io/badge/Docker-Compose-2496ED?style=for-the-badge&logo=docker&logoColor=white)](https://docs.docker.com/compose/)
[![PIA VPN](https://img.shields.io/badge/VPN-PIA_%2B_Gluetun-4BB749?style=for-the-badge&logo=wireguard&logoColor=white)](https://github.com/qdm12/gluetun)
[![Linux](https://img.shields.io/badge/OS-Ubuntu%20%7C%20Debian%20%7C%20Pi%20OS-FCC624?style=for-the-badge&logo=linux&logoColor=black)](#quick-start)

[Quick Start](#quick-start) • [Services & Ports](#services--ports) • [Architecture](#how-the-stack-works) • [VPN Killswitch](#vpn--4-layer-killswitch) • [Storage & SMB Offload](#storage-layout--smb-offload) • [App Setup](#step-by-step-post-install-setup) • [Troubleshooting](#verification--troubleshooting)

</div>

---

## Quick Start

### Prerequisites
- A Linux machine (**Ubuntu**, **Debian**, **Raspberry Pi OS 64-bit**, etc.) with `curl` and `sudo`
- An active **Private Internet Access (PIA)** subscription using your `p1234567` service username (**not** your billing email)

### One-Command Installer

```bash
bash <(curl -fsSL [https://raw.githubusercontent.com/tiegamesout/arr/main/install.sh](https://raw.githubusercontent.com/tiegamesout/arr/main/install.sh))
```

### What `install.sh` Automates
1. **Docker Setup:** Installs Docker Engine and the Docker Compose plugin if not already present.
2. **Interactive Prompts:** Asks for your timezone (`TZ`), base storage folder (default `~/data`), PIA username/password, and PIA server region.
3. **Stack Deployment:** Generates `~/arr-stack/.env` and `~/arr-stack/docker-compose.yml` with proper `PUID`/`PGID` permissions and starts all containers.
4. **qBittorrent Auto-Config:** Waits for the VPN tunnel to come online, then configures qBittorrent via API with save path `/data/torrents`, `tun0` VPN interface binding, public tracker lists, and a random admin password saved to `~/arr-stack/.qbit_password`.

---

## Services & Ports

| Service | Role | Web UI URL | Internal Docker Host | Description |
| :--- | :--- | :--- | :--- | :--- |
| **Gluetun** | PIA VPN + Firewall | — | `gluetun` | Connects to PIA over OpenVPN/WireGuard, applies strict firewall rules, and exposes port `8080` for qBittorrent. |
| **VPN Watchdog** | Killswitch Monitor | — | `vpn-watchdog` | Checks Gluetun health every 5 seconds; stops qBittorrent immediately if the VPN drops and restarts it when healthy. |
| **qBittorrent** | Torrent Client | `http://SERVER_IP:8080` | `gluetun:8080` | Runs inside Gluetun's network namespace (`tun0` only). Pre-configured during install. |
| **Prowlarr** | Indexer Manager | `http://SERVER_IP:9696` | `http://prowlarr:9696` | Centralizes public/private trackers and automatically syncs indexers to Radarr and Sonarr. |
| **FlareSolverr** | Cloudflare Bypass | `http://SERVER_IP:8191` | `http://flaresolverr:8191` | Headless browser proxy that solves Cloudflare challenges for Prowlarr indexers. |
| **Radarr** | Movie Automation | `http://SERVER_IP:7878` | `http://radarr:7878` | Grabs movies via Prowlarr, sends them to qBittorrent (`radarr` category), and organizes files into `/data/Movies`. |
| **Sonarr** | TV Automation | `http://SERVER_IP:8989` | `http://sonarr:8989` | Tracks series/episodes, sends downloads to qBittorrent (`tv-sonarr` category), and organizes files into `/data/TV`. |
| **Seerr** | Media Requests | `http://SERVER_IP:5055` | `http://seerr:5055` | Unified Plex request portal (successor to Overseerr/Jellyseerr). Connects to Plex, Radarr, and Sonarr. |
| **Tautulli** | Plex Analytics | `http://SERVER_IP:8181` | `http://tautulli:8181` | Tracks Plex stream history, transcodes, and server stats *(monitors Plex; does not host Plex itself)*. |
| **Portainer** | Docker Management | `https://SERVER_IP:9443` | `https://portainer:9443` | Web GUI for inspecting container logs, restarting services, and managing Docker resources. |

---

## How the Stack Works

```text
User Request (Seerr :5055)
   │
   ├──► Movies ──► Radarr (:7878) ──┐
   └──► Shows  ──► Sonarr (:8989) ──┼──► Prowlarr (:9696) ◄──► FlareSolverr (:8191)
                                    │         │
                                    ▼         ▼
                            qBittorrent (:8080)
                        [Isolated inside Gluetun VPN]
                                    │
                                    ▼ (/data/torrents/<category>)
                      Radarr / Sonarr Auto-Import
                     ┌──────────────┴──────────────┐
                     ▼                             ▼
         Same Drive (Hardlink)          Remote Plex / SMB Share
      Instant move, 0x extra disk    Copies to /mnt/arr-remote -> Plex
                     │                             │
                     └──────────────┬──────────────┘
                                    ▼
                  Plex Media Server + Tautulli (:8181)
```

---

## VPN & 4-Layer Killswitch

1. **Shared Network Namespace (`network_mode: "service:gluetun"`):** qBittorrent has no independent network interface—every packet must pass through Gluetun's encrypted tunnel.
2. **Built-In Firewall:** Gluetun blocks all non-VPN traffic at the `iptables` level if the tunnel disconnects.
3. **Health-Gated Startup (`depends_on: service_healthy`):** Docker holds qBittorrent back until Gluetun passes its VPN healthcheck.
4. **Active Watchdog (`vpn-watchdog`):** Polls Gluetun every **5 seconds**—stops `qbittorrent` if the VPN becomes unhealthy and starts/restarts it once the tunnel recovers.

> [!NOTE]
> Because `vpn-watchdog` automatically restarts qBittorrent whenever Gluetun is healthy, running `docker stop qbittorrent` alone only pauses it for ~5 seconds. To stop qBittorrent permanently, stop both containers:
> ```bash
> docker stop vpn-watchdog qbittorrent
> ```

---

## Storage Layout & SMB Offload

### Folder Structure

```text
<BASE_DIR>/                        # Default: ~/data (mapped inside containers to /data)
├── torrents/                      # Container path: /data/torrents
│   ├── incomplete/                # Active downloads
│   ├── radarr/                    # Completed movie downloads (category: radarr)
│   └── tv-sonarr/                 # Completed TV downloads (category: tv-sonarr)
├── Movies/                        # Container path: /data/Movies (Plex Movies library)
└── TV/                            # Container path: /data/TV (Plex TV Shows library)

~/arr-stack/
├── .env                           # Active VPN credentials, region, timezone, and paths
├── .qbit_password                 # Auto-generated qBittorrent WebUI password
├── docker-compose.yml             # Main stack definition
├── docker-compose.override.yml    # Optional overrides (e.g., remote SMB volume mounts)
└── config/                        # Persistent app databases & configs
```

> [!IMPORTANT]
> **Always use `/data/...` inside app settings** (never host paths like `/home/...` or `/mnt/...`).

### Option 1: Single Local Drive (Hardlinks)
Keeping `torrents`, `Movies`, and `TV` on the same local drive allows Radarr and Sonarr to use **hardlinks**—completed downloads appear in `/data/Movies` or `/data/TV` instantly with **zero extra disk space** while seeding continues.

### Option 2: Offloading to a Remote Plex Server via SMB/CIFS
If Plex and your bulk storage drive (e.g., `/mnt/plex/media` on a 1.5 TB drive) live on a separate server:
1. Export `/mnt/plex/media` via Samba on your Plex server (`chmod -R 775 /mnt/plex/media`, owned by `<smb_user>:plex`).
2. Mount the share on your `arr-stack` host at `/mnt/arr-remote` in `/etc/fstab` (`cifs`, matching `uid`/`gid`, `dir_mode=0775,file_mode=0775,x-systemd.automount,_netdev`).
3. Map `/mnt/arr-remote/Movies` and `/mnt/arr-remote/TV` in `~/arr-stack/docker-compose.override.yml`:
   ```yaml
   services:
     radarr:
       volumes:
         - /mnt/arr-remote/Movies:/data/Movies
     sonarr:
       volumes:
         - /mnt/arr-remote/TV:/data/TV
   ```
4. Radarr and Sonarr will automatically copy completed files across the SMB share to your Plex drive and clean up local torrents once qBittorrent finishes seeding.

---

## Step-by-Step Post-Install Setup

### 1. qBittorrent (`http://SERVER_IP:8080`)
Configured automatically during install:
- **Username:** `admin`
- **Password:** Saved in `~/arr-stack/.qbit_password` (`cat ~/arr-stack/.qbit_password`)
- **Recommended Check:** Under **Tools → Options → Downloads**, verify **Default Torrent Management Mode** is `Automatic` and **Default Save Path** is `/data/torrents` so `radarr` and `tv-sonarr` torrents sort into `/data/torrents/<category>/`.

<details>
<summary><strong>Manual qBittorrent Fallback (if auto-config was skipped)</strong></summary>

1. **Downloads:** Set **Default Save Path** to `/data/torrents` and **Default Torrent Management Mode** to `Automatic`.
2. **BitTorrent:** Enable both *"Automatically append these trackers to new downloads"* options, paste [`trackers.txt`](trackers.txt), and add `https://raw.githubusercontent.com/ngosang/trackerslist/refs/heads/master/trackers_all.txt`.
3. **Advanced:** Set **Network Interface** to `tun0`.

</details>

### 2. Radarr (`:7878`) & Sonarr (`:8989`)
1. **Root Folders:** Go to **Settings → Media Management → Root Folders** and add `/data/Movies` (Radarr) and `/data/TV` (Sonarr).
2. **Download Client:** Go to **Settings → Download Clients → + → qBittorrent**:
   - **Host:** `gluetun` | **Port:** `8080`
   - **Username:** `admin` | **Password:** `cat ~/arr-stack/.qbit_password`
   - **Category:** `radarr` (Radarr) / `tv-sonarr` (Sonarr)

### 3. Prowlarr (`:9696`) & FlareSolverr (`:8191`)
1. **FlareSolverr:** Go to **Settings → Indexers → + → FlareSolverr**, set **Host** to `http://flaresolverr:8191`, and add tag `flaresolverr`.
2. **Indexers:** Add your trackers and tag any Cloudflare-protected indexer with `flaresolverr`.
3. **Sync Apps:** Go to **Settings → Apps** and connect Radarr (`http://radarr:7878`) and Sonarr (`http://sonarr:8989`) using their API keys (**Settings → General**).

### 4. Seerr (`:5055`)
1. Open `http://SERVER_IP:5055`, sign in with **Plex**, and select your libraries.
2. Add **Radarr** (`radarr`, port `7878`, root folder `/data/Movies`) and **Sonarr** (`sonarr`, port `8989`, root folder `/data/TV`) using their API keys.

### 5. Tautulli (`:8181`) & Plex Subtitles
- **Tautulli:** Open `http://SERVER_IP:8181` and connect it to your Plex Media Server (`32400`).
- **Plex Libraries:** Point Plex's Movies and TV libraries to `<BASE_DIR>/Movies` and `<BASE_DIR>/TV` (or `/mnt/plex/media/Movies` and `/mnt/plex/media/TV` on SMB setups).
- **Plex Auto-Subtitles:** Under **Plex Account Settings → Audio & Subtitle Settings**, enable **Automatically select audio and subtitle tracks**, pick your preferred language, and set **Auto-Select Subtitle Mode** to **Always enabled** (or **Shown with foreign audio**).

---

## Verification & Troubleshooting

### Check VPN & Killswitch
```bash
# 1. Confirm qBittorrent exits through a PIA IP (not your home IP)
docker exec qbittorrent curl -s ifconfig.me && echo ""

# 2. Watch live killswitch events
docker logs -f vpn-watchdog

# 3. Test killswitch (qBittorrent should stop within ~5 seconds)
docker stop gluetun && sleep 6 && docker ps -a --filter "name=qbittorrent"
docker start gluetun
```

> [!CAUTION]
> Wrong PIA username or region? Inspect `docker logs gluetun`. Valid PIA region names are listed in the [Gluetun PIA Provider Wiki](https://github.com/qdm12/gluetun-wiki/blob/main/setup/providers/private-internet-access.md).

### Common Fixes

| Issue | Solution |
| :--- | :--- |
| **`Stale file handle` on SMB mount** | Stop `radarr`/`sonarr`, run `sudo systemctl stop mnt-arr\\x2dremote.automount && sudo umount -l /mnt/arr-remote && sudo systemctl start mnt-arr\\x2dremote.automount`, then run `docker compose up -d --force-recreate radarr sonarr`. |
| **Downloads land in `/data/torrents` root** | In qBittorrent (**Tools → Options → Downloads**), set **Default Torrent Management Mode** to `Automatic`. |
| **`Hardlinking failed, fallback to copy` log** | Normal when offloading over SMB—Radarr/Sonarr copies across the network and deletes the local torrent after seeding finishes. |

### Update Everything
```bash
# Pull newest images and re-apply qBittorrent settings (keeps .env & configs)
bash <(curl -fsSL [https://raw.githubusercontent.com/tiegamesout/arr/main/install.sh](https://raw.githubusercontent.com/tiegamesout/arr/main/install.sh))

# Or apply manual edits to ~/arr-stack/.env or docker-compose.yml
cd ~/arr-stack && docker compose up -d
```<div align="center">

# `arr-stack` — Complete Automated Media Stack with PIA VPN & Multi-Layer Killswitch

**A single-command, production-ready Docker deployment that automates movie and TV discovery, indexer management, Cloudflare bypass, VPN-isolated torrenting, network SMB offloading, and Plex request/analytics tracking.**

[![Docker](https://img.shields.io/badge/Docker-Compose-2496ED?style=for-the-badge&logo=docker&logoColor=white)](https://docs.docker.com/compose/)
[![PIA VPN](https://img.shields.io/badge/VPN-PIA_%2B_Gluetun-4BB749?style=for-the-badge&logo=wireguard&logoColor=white)](https://github.com/qdm12/gluetun)
[![Linux](https://img.shields.io/badge/OS-Ubuntu%20%7C%20Debian%20%7C%20Pi%20OS-FCC624?style=for-the-badge&logo=linux&logoColor=black)](#1-quick-start-installation)

</div>

---

## Table of Contents

1. [How the Stack Works End-to-End](#1-how-the-stack-works-end-to-end)
2. [Included Services & Ports](#2-included-services--ports)
3. [Quick Start Installation](#3-quick-start-installation)
4. [VPN & 4-Layer Killswitch Architecture](#4-vpn--4-layer-killswitch-architecture)
5. [Storage Layout, Hardlinks & Remote Plex/SMB Offload](#5-storage-layout-hardlinks--remote-plexsmb-offload)
6. [Step-by-Step Post-Install Configuration](#6-step-by-step-post-install-configuration)
7. [Plex Subtitles & Playback Setup](#7-plex-subtitles--playback-setup)
8. [Verification, Troubleshooting & Daily Maintenance](#8-verification-troubleshooting--daily-maintenance)

---

## 1. How the Stack Works End-to-End

Every component in `arr-stack` automates one link in the media pipeline so you only interact with a clean request interface (or add a title in Radarr/Sonarr) while downloads, VPN routing, file organization, and Plex library updates run hands-free:

```text
User Request (Seerr)
   │
   ├──► Movie Request ──► Radarr (:7878) ──┐
   └──► TV Request    ──► Sonarr (:8989) ──┼──► Prowlarr (:9696) ◄──► FlareSolverr (:8191)
                                           │         │ (finds best torrent release)
                                           ▼         ▼
                                   qBittorrent (:8080)
                                 [Routed inside Gluetun PIA VPN]
                                           │
                                           ▼ (downloads to /data/torrents/<category>)
                           Radarr / Sonarr Auto-Import
                          ┌────────────────┴────────────────┐
                          ▼                                 ▼
              Same Drive (Hardlink)             Remote Plex / SMB Share
           Instant move, 0x extra space      Copies to /mnt/arr-remote -> Plex
                          │                                 │
                          └────────────────┬────────────────┘
                                           ▼
                         Plex Media Server + Tautulli (:8181)
