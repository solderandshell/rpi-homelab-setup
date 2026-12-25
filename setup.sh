#!/usr/bin/env bash
# One-click installer for rpi-homelab-setup.
#
# Usage:
#   ./setup.sh                                   # interactive prompt
#   ./setup.sh --profiles core,dns,monitoring    # choose profiles non-interactively
#   ./setup.sh --all --yes                       # everything, no questions
#   ./setup.sh --dry-run --all                   # show what would happen, change nothing
#   ./setup.sh --no-start --all                  # copy stacks and generate .env files only
#
# Safe to re-run: existing .env files are never overwritten.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"

PROFILES="core,dns,monitoring,downloads,media"
PROFILES_SET=0
DRY_RUN=0
NO_START=0
ASSUME_YES=0
WITH_TIMERS=1
PUBLIC_BOARD=0
INSTALL_TAILSCALE=0
STACKS_DIR="${STACKS_DIR:-/opt/stacks}"
DATA_DIR="${DATA_DIR:-/srv/data}"
BACKUP_DIR="${BACKUP_DIR:-/mnt/backup}"
DBSNAP_DIR="${DBSNAP_DIR:-/opt/stacks-dbsnap}"
TZ_VAL="${TZ:-Etc/UTC}"
ADMIN_BIND_IP="${ADMIN_BIND_IP:-auto}"
HOST_URL="${HOST_URL:-}"
NTFY_URL="${NTFY_URL:-}"
NTFY_TOPIC="${NTFY_TOPIC:-homelab-updates}"
ABB_HOSTNAME="${ABB_HOSTNAME:-audiobookbay.lu}"

usage() {
  cat <<'EOF'
One-click Raspberry Pi homelab setup (Docker Compose, modular profiles).

Options:
  --profiles LIST      Comma-separated: core,dns,monitoring,downloads,media,extras
  --all                Select all profiles (including extras)
  --stacks-dir PATH    Where Compose stacks live (default: /opt/stacks)
  --data-dir PATH      Media and download root (default: /srv/data)
  --backup-dir PATH    Backup archive target on a separate disk (default: /mnt/backup)
  --tz ZONE            Time zone, e.g. Europe/London (default: Etc/UTC)
  --admin-ip IP|auto   Bind address for Dockge/Dozzle (default: auto = Tailscale else LAN)
  --host-url URL       Base URL for app links, e.g. http://<pi-ip>
  --ntfy-url URL       Optional ntfy topic URL for health alerts (default: empty)
  --no-timers          Skip the systemd timers (SQLite snapshots, health check, audiobooks, status panel)
  --public-board       Show the Homarr board to anyone on your network without signing in
  --install-tailscale  Install Tailscale (does not authenticate; you run `sudo tailscale up`)
  --no-start           Prepare folders, .env files and Compose files without starting containers
  --dry-run            Print actions without changing the system
  --yes                Skip interactive confirmation
  -h, --help           Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profiles)          PROFILES="${2:-}"; PROFILES_SET=1; shift ;;
    --all)               PROFILES="core,dns,monitoring,downloads,media,extras"; PROFILES_SET=1 ;;
    --stacks-dir)        STACKS_DIR="${2:-}"; shift ;;
    --data-dir)          DATA_DIR="${2:-}"; shift ;;
    --backup-dir)        BACKUP_DIR="${2:-}"; shift ;;
    --tz)                TZ_VAL="${2:-}"; shift ;;
    --admin-ip)          ADMIN_BIND_IP="${2:-}"; shift ;;
    --host-url)          HOST_URL="${2:-}"; shift ;;
    --ntfy-url)          NTFY_URL="${2:-}"; shift ;;
    --with-timers)       WITH_TIMERS=1 ;;   # now the default, kept for old commands
    --no-timers)         WITH_TIMERS=0 ;;
    --public-board)      PUBLIC_BOARD=1 ;;
    --install-tailscale) INSTALL_TAILSCALE=1 ;;
    --no-start)          NO_START=1 ;;
    --dry-run)           DRY_RUN=1 ;;
    --yes)               ASSUME_YES=1 ;;
    -h|--help)           usage; exit 0 ;;
    *)                   echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

# Profile -> stack directories in startup order.
profile_stacks() {
  case "$1" in
    core)       echo "dockge dozzle homarr filebrowser syncthing diun" ;;
    dns)        echo "unbound pihole" ;;
    monitoring) echo "ntfy uptime-kuma beszel scrutiny backup" ;;
    downloads)  echo "qbittorrent" ;;
    media)      echo "prowlarr byparr sonarr radarr lidarr bazarr jellyseerr recyclarr unpackerr cleanuparr jellyfin navidrome audiobookshelf audiobookrequest audiobookbay yamtrack" ;;
    extras)     echo "homeassistant musicassistant wyoming firefox" ;;
    *)          echo "Unknown profile: $1" >&2; exit 2 ;;
  esac
}

run_cmd() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] $*"
  else
    "$@"
  fi
}

rand_hex() { openssl rand -hex "${1:-32}"; }
rand_b64() { openssl rand -base64 "${1:-18}"; }

detect_ips() {
  local ts_ip="" lan_ip=""
  if command -v tailscale >/dev/null 2>&1; then
    ts_ip="$(tailscale ip -4 2>/dev/null | head -n 1 || true)"
  fi
  lan_ip="$(hostname -I 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i !~ /^127\./ && $i !~ /^172\./ && $i !~ /^100\./) {print $i; exit}}' || true)"
  if [[ "$ADMIN_BIND_IP" == "auto" ]]; then
    ADMIN_BIND_IP="${ts_ip:-${lan_ip:-127.0.0.1}}"
  fi
  if [[ -z "$HOST_URL" ]]; then
    HOST_URL="http://${lan_ip:-$(hostname).local}"
  fi
}

if [[ "$ASSUME_YES" -eq 0 && "$DRY_RUN" -eq 0 && -t 0 ]]; then
  echo "=== Raspberry Pi Homelab Setup ==="
  if [[ "$PROFILES_SET" -eq 0 ]]; then
    echo "Available profiles: core, dns, monitoring, downloads, media, extras"
    read -r -p "Profiles to install [$PROFILES]: " ans
    PROFILES="${ans:-$PROFILES}"
  fi
  read -r -p "Time zone [$TZ_VAL]: " ans
  TZ_VAL="${ans:-$TZ_VAL}"
  read -r -p "Data folder [$DATA_DIR]: " ans
  DATA_DIR="${ans:-$DATA_DIR}"
  read -r -p "Backup folder [$BACKUP_DIR]: " ans
  BACKUP_DIR="${ans:-$BACKUP_DIR}"
fi

# Resolve unique stack list in order.
SELECTED=()
IFS=',' read -r -a PROF_LIST <<< "$PROFILES"
for p in "${PROF_LIST[@]}"; do
  p="${p// /}"
  [[ -z "$p" ]] && continue
  for s in $(profile_stacks "$p"); do
    SELECTED+=("$s")
  done
done

detect_ips
PUID_VAL="${PUID:-$(id -u)}"
PGID_VAL="${PGID:-$(id -g)}"

selected() { [[ " ${SELECTED[*]} " == *" $1 "* ]]; }

# Alerts go to your own ntfy container unless you gave another ntfy URL.
DIUN_NTFY="${NTFY_URL%/*}"
HEALTH_NTFY="$NTFY_URL"
BACKUP_NTFY=""
if [[ -z "$NTFY_URL" ]] && selected ntfy; then
  DIUN_NTFY="http://ntfy:80"
  HEALTH_NTFY="http://127.0.0.1:8083/homelab-alerts"
  BACKUP_NTFY="ntfy://ntfy:80/homelab-backup?scheme=http"
fi

echo "Plan:"
echo "  Profiles     : $PROFILES"
echo "  Stacks (${#SELECTED[@]}) : ${SELECTED[*]}"
echo "  Stacks dir   : $STACKS_DIR"
echo "  Data dir     : $DATA_DIR"
echo "  Backup dir   : $BACKUP_DIR"
echo "  Time zone    : $TZ_VAL"
echo "  Admin bind   : $ADMIN_BIND_IP  (Dockge :5001, Dozzle :8082)"
echo "  Base URL     : $HOST_URL"
echo "  Timers       : $WITH_TIMERS"
echo "  Tailscale    : $INSTALL_TAILSCALE"
echo "  Start stacks : $((1 - NO_START))"

if [[ "$ASSUME_YES" -eq 0 && "$DRY_RUN" -eq 0 && -t 0 ]]; then
  read -r -p "Proceed? [y/N]: " ok
  [[ "$ok" =~ ^[Yy]$ ]] || { echo "Cancelled."; exit 0; }
fi

# 1. Prerequisites
if ! command -v openssl >/dev/null 2>&1 || ! command -v sqlite3 >/dev/null 2>&1; then
  run_cmd sudo apt-get update -qq
  run_cmd sudo apt-get install -y -qq ca-certificates curl openssl sqlite3
fi

if ! command -v docker >/dev/null 2>&1; then
  echo "Installing Docker via official get.docker.com script..."
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] curl -fsSL https://get.docker.com | sudo sh && sudo usermod -aG docker $USER"
  else
    curl -fsSL https://get.docker.com | sudo sh
    sudo usermod -aG docker "$USER"
    echo "NOTE: log out and back in (or run 'newgrp docker') if docker asks for sudo."
  fi
fi

if [[ "$INSTALL_TAILSCALE" -eq 1 ]] && ! command -v tailscale >/dev/null 2>&1; then
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] curl -fsSL https://tailscale.com/install.sh | sh"
  else
    curl -fsSL https://tailscale.com/install.sh | sh
    echo "Run 'sudo tailscale up' afterwards to connect your tailnet."
  fi
fi

if [[ -r /sys/fs/cgroup/cgroup.controllers ]] && ! grep -qw memory /sys/fs/cgroup/cgroup.controllers; then
  echo "NOTE: memory limits are off in this kernel, so the mem_limit caps do nothing yet."
  echo "      Add 'cgroup_enable=memory cgroup_memory=1' to the end of the line in /boot/firmware/cmdline.txt and reboot."
fi

# 2. Directories. Only these folders get an owner: files already inside them are left alone.
make_dir() { run_cmd sudo install -d -o "$PUID_VAL" -g "$PGID_VAL" "$@"; }
run_cmd sudo mkdir -p "$DBSNAP_DIR" "$BACKUP_DIR"
make_dir "$STACKS_DIR"
if ! make_dir "$DATA_DIR" "$DATA_DIR"/{media,torrents,sync,downloads} \
  "$DATA_DIR"/media/{movies,tv,music,music/Soulseek,audiobooks} \
  "$DATA_DIR"/torrents/{movies,tv,music,books,incomplete,slskd-incomplete}; then
  echo "WARN: could not set the owner in $DATA_DIR (normal on NTFS/exFAT; mount it with uid=$PUID_VAL,gid=$PGID_VAL)." >&2
fi
if ! mountpoint -q "$BACKUP_DIR" 2>/dev/null; then
  echo "WARN: $BACKUP_DIR is not a separate drive, so backups will sit on the system disk." >&2
fi

# 3. Docker network (shared bridge so containers reach each other by name)
if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[dry-run] docker network create --subnet 172.30.1.0/24 homelab (if missing)"
elif ! sudo docker network inspect homelab >/dev/null 2>&1; then
  sudo docker network create --subnet 172.30.1.0/24 homelab
fi

# 4. Copy stack templates and create .env files (idempotent: never overwrite existing .env)
if [[ "$DRY_RUN" -eq 0 && ! -f "$STACKS_DIR/.env" ]]; then
  # The subshell keeps this umask away from the files copied later.
  (umask 077; cat > "$STACKS_DIR/.env" <<EOF
TZ=$TZ_VAL
PUID=$PUID_VAL
PGID=$PGID_VAL
STACKS_DIR=$STACKS_DIR
DATA_DIR=$DATA_DIR
BACKUP_DIR=$BACKUP_DIR
DBSNAP_DIR=$DBSNAP_DIR
ADMIN_BIND_IP=$ADMIN_BIND_IP
HOST_URL=$HOST_URL
NTFY_URL=$NTFY_URL
NTFY_TOPIC=$NTFY_TOPIC
ABB_HOSTNAME=$ABB_HOSTNAME
EOF
  )
fi
# Dockge reads global.env, so stacks restarted from its page get the same settings.
if [[ "$DRY_RUN" -eq 0 ]]; then ln -sfn .env "$STACKS_DIR/global.env"; fi

write_env_if_missing() {
  local target="$1" content="$2"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] write $target (if missing)"
    return
  fi
  if [[ ! -f "$target" ]]; then
    (umask 077; printf '%s\n' "$content" > "$target"; chmod 600 "$target")
  fi
}

for s in "${SELECTED[@]}"; do
  src="$HERE/stacks/$s"
  dst="$STACKS_DIR/$s"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] copy $src -> $dst"
    continue
  fi
  install -d -m 0755 "$dst"
  for f in "$src"/*; do
    base="$(basename "$f")"
    case "$base" in
      *.example)
        [[ -f "$dst/$base" ]] || install -m 0644 "$f" "$dst/$base"
        ;;
      *.sh)
        install -m 0755 "$f" "$dst/$base"
        ;;
      *)
        install -m 0644 "$f" "$dst/$base"
        ;;
    esac
  done
  # Create the ./folders a stack mounts. Docker would create them as root, and apps that run
  # as your user (Jellyfin, Navidrome, Audiobookshelf...) could then not write to them.
  while IFS= read -r d; do
    [[ -e "$dst/$d" ]] || install -d -m 0755 "$dst/$d"
  done < <(sed -n 's#^ *- \./\([^:]*\):.*#\1#p' "$dst/compose.yaml")

  case "$s" in
    homarr)
      [[ -f "$dst/integrations.env" ]] || install -m 0600 "$src/integrations.env.example" "$dst/integrations.env"
      write_env_if_missing "$dst/.env" "SECRET_ENCRYPTION_KEY=$(rand_hex 32)
HOMARR_ADMIN_PASSWORD=$(rand_hex 12)
TZ=$TZ_VAL"
      ;;
    pihole)
      write_env_if_missing "$dst/.env" "PIHOLE_PASSWORD=$(rand_b64 18)
TZ=$TZ_VAL"
      ;;
    beszel)
      write_env_if_missing "$dst/.env" "BESZEL_KEY=
TZ=$TZ_VAL"
      ;;
    diun)
      if [[ -n "$DIUN_NTFY" ]]; then
        write_env_if_missing "$dst/.env" "DIUN_NOTIF_NTFY_ENDPOINT=$DIUN_NTFY
DIUN_NOTIF_NTFY_TOPIC=$NTFY_TOPIC
DIUN_NOTIF_NTFY_PRIORITY=2"
      else
        write_env_if_missing "$dst/.env" "# Set DIUN_NOTIF_NTFY_ENDPOINT / DIUN_NOTIF_NTFY_TOPIC to enable alerts."
      fi
      ;;
    backup)
      write_env_if_missing "$dst/.env" "BACKUP_NOTIFICATION_URLS=$BACKUP_NTFY"
      ;;
    filebrowser)
      write_env_if_missing "$dst/.env" "FILEBROWSER_ADMIN_PASSWORD=$(rand_hex 12)"
      ;;
    qbittorrent)
      write_env_if_missing "$dst/.env" "$(sed -e "s|^TZ=.*|TZ=$TZ_VAL|" -e "s|^PUID=.*|PUID=$PUID_VAL|" -e "s|^PGID=.*|PGID=$PGID_VAL|" -e "s|^DATA_DIR=.*|DATA_DIR=$DATA_DIR|" "$src/.env.example")"
      write_env_if_missing "$dst/slskd.env" "SLSKD_USERNAME=admin
SLSKD_PASSWORD=$(rand_b64 14)"
      ;;
    unpackerr)
      write_env_if_missing "$dst/.env" "SONARR_API_KEY=
RADARR_API_KEY=
LIDARR_API_KEY=
TZ=$TZ_VAL
PUID=$PUID_VAL
PGID=$PGID_VAL
DATA_DIR=$DATA_DIR"
      ;;
    audiobookbay)
      write_env_if_missing "$dst/.env" "DL_USERNAME=
DL_PASSWORD="
      ;;
    yamtrack)
      write_env_if_missing "$dst/.env" "SECRET=$(rand_hex 32)
REGISTRATION=True
YAMTRACK_CSRF=$HOST_URL:8000"
      ;;
    recyclarr)
      mkdir -p "$dst/config"
      [[ -f "$dst/config/recyclarr.yml" ]] || cp "$src/recyclarr.yml.example" "$dst/config/recyclarr.yml"
      ;;
  esac
done

# 5. Optional host timers (SQLite snapshot, health check, audiobook hardlinks)
if [[ "$WITH_TIMERS" -eq 1 ]]; then
  run_cmd sudo install -m 0755 "$HERE/scripts/db-snapshot.sh" /usr/local/sbin/homelab-db-snapshot.sh
  run_cmd sudo install -m 0755 "$HERE/scripts/health-check.sh" /usr/local/sbin/homelab-health.sh
  run_cmd sudo install -m 0755 "$HERE/scripts/verify-backup.sh" /usr/local/sbin/homelab-verify-backup.sh
  run_cmd sudo install -m 0755 "$HERE/scripts/link-audiobooks.sh" /usr/local/bin/homelab-link-audiobooks.sh
  run_cmd sudo install -m 0755 "$HERE/scripts/status/homelab-status.py" /usr/local/sbin/homelab-status.py
  run_cmd sudo install -d -m 0755 /var/lib/homelab-status/www
  run_cmd sudo install -m 0644 "$HERE/scripts/status/alerts.html" /var/lib/homelab-status/www/alerts.html
  if [[ "$DRY_RUN" -eq 0 ]]; then
    sudo tee /etc/systemd/system/homelab-db-snapshot.service >/dev/null <<EOF
[Unit]
Description=Consistent SQLite snapshots for homelab stacks

[Service]
Type=oneshot
Environment=STACKS_DIR=$STACKS_DIR
Environment=DBSNAP_DIR=$DBSNAP_DIR
ExecStart=/usr/local/sbin/homelab-db-snapshot.sh
EOF
    sudo tee /etc/systemd/system/homelab-db-snapshot.timer >/dev/null <<'EOF'
[Unit]
Description=Run SQLite snapshots daily at 03:15

[Timer]
OnCalendar=*-*-* 03:15:00
Persistent=true

[Install]
WantedBy=timers.target
EOF
    sudo tee /etc/systemd/system/homelab-health.service >/dev/null <<EOF
[Unit]
Description=Homelab host health check

[Service]
Type=oneshot
Environment=BACKUP_DIR=$BACKUP_DIR
Environment=NTFY_URL=$HEALTH_NTFY
ExecStart=/usr/local/sbin/homelab-health.sh
EOF
    sudo tee /etc/systemd/system/homelab-health.timer >/dev/null <<'EOF'
[Unit]
Description=Check homelab health every 10 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=10min

[Install]
WantedBy=timers.target
EOF
    sudo tee /etc/systemd/system/homelab-audiobooks.service >/dev/null <<EOF
[Unit]
Description=Hardlink finished audiobooks into the library

[Service]
Type=oneshot
User=$PUID_VAL
Group=$PGID_VAL
Environment=DATA_DIR=$DATA_DIR
ExecStart=/usr/local/bin/homelab-link-audiobooks.sh
EOF
    sudo tee /etc/systemd/system/homelab-audiobooks.timer >/dev/null <<'EOF'
[Unit]
Description=Link finished audiobooks every 5 minutes

[Timer]
OnBootSec=3min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
EOF
    sudo tee /etc/systemd/system/homelab-status.service >/dev/null <<EOF
[Unit]
Description=Write the homelab status panel

[Service]
Type=oneshot
Environment=BACKUP_DIR=$BACKUP_DIR
Environment=DATA_DIR=$DATA_DIR
Environment=NTFY_TOPIC=$NTFY_TOPIC
# Containers you keep stopped on purpose, separated by spaces:
Environment="STOPPED_ON_PURPOSE="
ExecStart=/usr/local/sbin/homelab-status.py
EOF
    sudo tee /etc/systemd/system/homelab-status.timer >/dev/null <<'EOF'
[Unit]
Description=Refresh the homelab status panel every 2 minutes

[Timer]
OnBootSec=1min
OnUnitActiveSec=2min

[Install]
WantedBy=timers.target
EOF
    sudo tee /etc/systemd/system/homelab-status-web.service >/dev/null <<'EOF'
[Unit]
Description=Homelab status panel for the Homarr board (:8099)
After=network-online.target

[Service]
ExecStart=/usr/bin/python3 -m http.server 8099 --bind 0.0.0.0 --directory /var/lib/homelab-status/www
DynamicUser=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
NoNewPrivileges=yes
MemoryMax=48M
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
    sudo systemctl daemon-reload
    sudo systemctl enable --now homelab-db-snapshot.timer homelab-health.timer homelab-audiobooks.timer \
      homelab-status.timer homelab-status-web.service
    # OnUnitActiveSec counts from a first run, so give each timer one now.
    sudo systemctl start --no-block homelab-audiobooks.service homelab-status.service
  else
    echo "[dry-run] install and enable the snapshot, health, audiobook and status timers"
  fi
fi

# 6. Start selected stacks. One app failing does not stop the rest.
FAILED=()
if [[ "$NO_START" -eq 0 ]]; then
  for s in "${SELECTED[@]}"; do
    dst="$STACKS_DIR/$s"
    if [[ "$DRY_RUN" -eq 1 ]]; then
      echo "[dry-run] docker compose --env-file $STACKS_DIR/.env -f $dst/compose.yaml up -d"
      continue
    fi
    if [[ "$s" == "pihole" ]] && ! sudo docker inspect pihole >/dev/null 2>&1 \
      && ss -lntu 2>/dev/null | grep -q ':53 '; then
      echo "SKIP pihole: port 53 is already in use (disable systemd-resolved stub listener first)."
      continue
    fi
    env_args=(--env-file "$STACKS_DIR/.env")
    if [[ -f "$dst/.env" ]]; then env_args+=(--env-file "$dst/.env"); fi
    services=()
    if [[ "$s" == "qbittorrent" ]] && ! grep -qE '^(WIREGUARD_PRIVATE_KEY|OPENVPN_USER)=.' "$dst/.env"; then
      echo "SKIP qbittorrent: fill in your VPN settings in $dst/.env, then run setup.sh again."
      continue
    fi
    if [[ "$s" == "beszel" ]] && ! grep -q '^BESZEL_KEY=.' "$dst/.env"; then
      services=(beszel)   # the agent needs the key from Beszel's own page first
    fi
    if ! sudo docker compose "${env_args[@]}" -f "$dst/compose.yaml" up -d ${services[@]+"${services[@]}"}; then
      FAILED+=("$s")
    fi
  done
fi

# 7. Homarr board
if [[ "$NO_START" -eq 0 ]] && selected homarr; then
  board_args=()
  if [[ "$PUBLIC_BOARD" -eq 1 ]]; then board_args=(--public); fi
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] $STACKS_DIR/homarr/setup-dashboard.sh ${board_args[*]-}"
  elif ! "$STACKS_DIR/homarr/setup-dashboard.sh" ${board_args[@]+"${board_args[@]}"}; then
    FAILED+=("homarr-board")
  fi
fi

echo ""
echo "=== Done ==="
if (( ${#FAILED[@]} )); then echo "DID NOT START: ${FAILED[*]} (see the messages above, fix, then run setup.sh again)"; fi
echo "Next steps (secrets are generated locally, never shipped in this repo):"
echo "  - Homarr       : $HOST_URL:7575  (user admin, password in $STACKS_DIR/homarr/.env; widget logins go in $STACKS_DIR/homarr/integrations.env)"
echo "  - Dockge       : http://$ADMIN_BIND_IP:5001"
echo "  - Dozzle       : http://$ADMIN_BIND_IP:8082"
echo "  - Pi-hole      : $HOST_URL:8081/admin  (password in $STACKS_DIR/pihole/.env)"
echo "  - Jellyfin     : $HOST_URL:8096"
echo "  - Navidrome    : $HOST_URL:4533"
echo "  - Audiobookshelf: $HOST_URL:13378"
echo "  - Uptime Kuma  : $HOST_URL:3002"
echo "  - Beszel       : $HOST_URL:8084  (add agent key to $STACKS_DIR/beszel/.env)"
echo "  - Scrutiny     : $HOST_URL:8086"
echo "  - ntfy         : $HOST_URL:8083"
echo "  - FileBrowser  : $HOST_URL:8085  (user admin, password in $STACKS_DIR/filebrowser/.env)"
echo "  - Syncthing    : $HOST_URL:8384"
echo "  - Yamtrack     : $HOST_URL:8000  (create user, then set REGISTRATION=False)"
echo ""
echo "Before using downloads, fill in your own VPN credentials in $STACKS_DIR/qbittorrent/.env."
echo "Keep $STACKS_DIR/pihole/.env and all other .env files private."
if (( ${#FAILED[@]} )); then exit 1; fi
