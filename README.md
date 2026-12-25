# Raspberry Pi homelab setup

A clean, modular Docker Compose blueprint for turning a headless Raspberry Pi (64-bit Pi OS Lite) into a self-hosted
homelab — with **no auto-updates**, **memory caps on every container**, **VPN kill switch for downloads**,
**recursive local DNS**, and **consistent nightly backups**.

Nothing personal, no API keys, and no pre-filled passwords are in this repository. `./setup.sh` generates fresh
random secrets locally on your Pi.

> **Status:** new. The installer was tested on a Raspberry Pi 4 with system changes intercepted, and 13 of the 34 stacks
> were started as isolated copies. It has not yet had a full run on a freshly flashed card, so try it on a spare one first
> and report what breaks.

## What's included (choose with `--profiles`)

| Profile | Services | Default ports |
|---|---|---|
| `core` | Dockge, Dozzle, Homarr (+ limited socket proxy, ready-made board), FileBrowser, Syncthing, Diun | `5001`, `8082`, `7575`, `8085`, `8384` |
| `dns` | Pi-hole v6 + Unbound (recursive DNS on `127.0.0.1:5335`) | `53`, `8081`, `8443` |
| `monitoring` | Uptime Kuma, Beszel (+ agent), Scrutiny, ntfy, docker-volume-backup | `3002`, `8084`, `8086`, `8083` |
| `downloads` | gluetun (VPN kill switch + HTTP proxy), qBittorrent, slskd | `8090`, `5030` |
| `media` | Jellyfin, Navidrome, Audiobookshelf, AudiobookRequest, AudiobookBay, Sonarr, Radarr, Lidarr, Prowlarr, Bazarr, Jellyseerr, Recyclarr, Unpackerr, Cleanuparr, Byparr, Yamtrack (+ Redis) | `8096`, `4533`, `13378`, `8001`, `5078`, `8989`, `7878`, `8686`, `9696`, `6767`, `5055`, `11011`, `8000` |
| `extras` *(opt-in)* | Home Assistant, Music Assistant (+ bgutil POT), Wyoming Whisper & Piper, Firefox | `8123`, `8095`, `3000`, `3001` |

## What you need

- A Raspberry Pi 4 or 5 (8 GB RAM recommended for the full `media` + `downloads` stack; use `core,dns,monitoring` on smaller boards)
- 64-bit Raspberry Pi OS Lite (booting from a USB SSD is strongly recommended over a microSD card)
- A separate external drive mounted at `/mnt/backup` before relying on nightly backups

## Quick start (one command)

```bash
git clone https://github.com/solderandshell/rpi-homelab-setup.git
cd rpi-homelab-setup
chmod +x setup.sh scripts/*.sh
./setup.sh
```

It asks four questions, then installs everything, creates passwords and sets up the Homarr board. Or non-interactive:

```bash
./setup.sh --profiles core,dns,monitoring,downloads,media --tz Europe/London --yes
```

Preview without changing anything first:

```bash
./setup.sh --dry-run --all
```

Options include `--all`, `--no-timers`, `--public-board`, `--install-tailscale`, `--no-start`, `--stacks-dir`, `--data-dir`, `--backup-dir`, `--admin-ip`, and `--ntfy-url`. Run `./setup.sh --help` for the full list.

## The Homarr board

Setup installs a finished board: 28 app tiles in four groups (Media, Automation, Operations, Tools) and 13 widgets,
with a desktop and a mobile layout. Only the apps you installed get a tile. The layout is in
[`stacks/homarr/board-template.json`](stacks/homarr/board-template.json).

- **Sign in** as `admin`. The password is `HOMARR_ADMIN_PASSWORD` in `/opt/stacks/homarr/.env`.
- **Connected for you:** Sonarr, Radarr, Lidarr, Prowlarr and Pi-hole, with keys read from your own Pi.
- **Needs you:** Jellyfin, Jellyseerr, qBittorrent, Beszel and Uptime Kuma, because you create those accounts yourself.
  Their widgets show an error until then. Put the logins in `/opt/stacks/homarr/integrations.env`, then run:
  ```bash
  /opt/stacks/homarr/setup-dashboard.sh
  ```
- **Uptime Kuma** also needs a status page with the slug `homelab`. For the **Beszel** graph, edit the widget and pick your system.
- **Status and alerts panels** come from a small page on port `8099`, refreshed every 2 minutes: backup age, throttling,
  disk health, free space, stopped containers, VPN, image updates and ntfy alerts. It has no login.
- Running the script again keeps your board. `--replace` rebuilds it and saves a copy of the database first.

The board installer writes to Homarr's database and was tested with the pinned version, v2.12.0. A newer Homarr may need changes to it.

## Design choices

- **No auto-updates:** Diun checks for new image tags at 06:00 and notifies you (if configured). You pull deliberately.
- **Admin isolation:** Dockge (`5001`) and Dozzle (`8082`) bind only to `ADMIN_BIND_IP` (auto-detected Tailscale IP first, falling back to your LAN IP). Homarr talks to Docker through `docker-socket-proxy` on an `internal: true` network instead of mounting `/var/run/docker.sock`. The proxy lets it list, start, stop and restart containers, and nothing else.
- **Single `/data` mount:** qBittorrent, slskd, Unpackerr, Sonarr, Radarr, and Lidarr share one `${DATA_DIR}:/data` mount so completed downloads are **hardlinked**, not copied.
- **Safe SQLite backups:** `scripts/db-snapshot.sh` runs `sqlite3 .backup` at `03:15` before `docker-volume-backup` archives `/opt/stacks` and `/opt/stacks-dbsnap` at `03:30` (excluding volatile `-shm`/`-wal`/`-journal` files and rotating app logs).
- **Resource limits:** Every container has a `mem_limit` and `json-file` log rotation (`10m` x 3).
- **Pinned image tags:** Compose files pin tested tags rather than floating `:latest` where upstream provides them.

## Post-install steps (things only you can supply)

1. **VPN (required for `downloads`):** Fill in your own provider credentials in `/opt/stacks/qbittorrent/.env`, then run `./setup.sh` again with the same options. It starts what was skipped and keeps your settings.
   Verify qBittorrent leaves through the VPN before adding torrents:
   ```bash
   docker exec qbittorrent curl -s https://ipinfo.io/org
   ```
2. **Beszel agent key:** Open `http://<pi-ip>:8084`, create your account, add `host.docker.internal` on port `45876`, paste the public key into `/opt/stacks/beszel/.env` as `BESZEL_KEY`, and run `./setup.sh` again. The agent is not started until the key is there.
3. ***arr wiring:** Add qBittorrent (`http://qbittorrent:8090`), Prowlarr (`http://prowlarr:9696`), and API keys into Sonarr, Radarr, Lidarr, Bazarr, Jellyseerr, Recyclarr (`/opt/stacks/recyclarr/config/recyclarr.yml`), and Unpackerr (`/opt/stacks/unpackerr/.env`).
4. **Pi-hole DNS:** Check `ss -lntup | grep ':53 '` is free (disable `systemd-resolved`'s stub listener if it holds port 53). Only point your router's LAN DNS at the Pi after verifying `dig @127.0.0.1 -p 5335 example.com` and `dig @127.0.0.1 example.com` both answer.
5. **Yamtrack:** Create your account at `http://<pi-ip>:8000`, then set `REGISTRATION=False` in `/opt/stacks/yamtrack/.env` and restart Yamtrack.
6. **Verify backups:** After the first `03:30` run, run `sudo /usr/local/sbin/homelab-verify-backup.sh`.

## Good to know

- **Memory limits:** Raspberry Pi OS can have them turned off. Setup tells you, and which line to add to `/boot/firmware/cmdline.txt`.
- **FileBrowser:** sign in as `admin` with the password in `/opt/stacks/filebrowser/.env`.
- **Containers you stop on purpose** show as a red alert on the status panel. List them in `STOPPED_ON_PURPOSE` in `/etc/systemd/system/homelab-status.service`, then run `sudo systemctl daemon-reload`.
- Keep this entire homelab behind your home LAN or a VPN such as Tailscale or WireGuard. Do **not** port-forward these services to the open internet.
- On Raspberry Pi OS, if a USB-to-SATA bridge blocks SMART commands in Scrutiny, add `usb-storage.quirks=<vendor>:<product>:u` to `/boot/firmware/cmdline.txt` and reboot.
- Disk names (`/dev/sda`, `/dev/sdb`) can swap across reboots — always mount drives by `LABEL=` or `UUID=` in `/etc/fstab`.
- Note on `qbittorrent`: if you recreate `gluetun`, recreate `qbittorrent` and `slskd` too (Compose's `depends_on: restart: true` handles this when started via Compose).

## Check the scripts without starting anything

```bash
for f in setup.sh scripts/*.sh stacks/homarr/*.sh; do bash -n "$f"; done
./setup.sh --dry-run --all
```

Licence: [MIT](LICENSE). `stacks/homarr/haproxy.cfg.template` is a modified copy of the one in [Tecnativa/docker-socket-proxy](https://github.com/Tecnativa/docker-socket-proxy) (Apache-2.0).
