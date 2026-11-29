<div align="center">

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
