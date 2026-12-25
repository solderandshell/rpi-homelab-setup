#!/usr/bin/env bash
# Install the Homarr board from board-template.json and connect its widgets.
# Safe to run again: it adds new logins and keys, and leaves your board alone.
#
#   ./setup-dashboard.sh             install the board, or refresh logins and keys
#   ./setup-dashboard.sh --replace   rebuild the board (copies the database first)
#   ./setup-dashboard.sh --public    with a new or rebuilt board: visible without signing in
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
STACKS_DIR="$(dirname "$HERE")"
CONTAINER="${HOMARR_CONTAINER:-homarr}"
REPLACE=0
PUBLIC=0
for a in "$@"; do
  case "$a" in
    --replace) REPLACE=1 ;;
    --public)  PUBLIC=1 ;;
    -h|--help) sed -n '2,8p' "$0"; exit 0 ;;
    *)         echo "Unknown option: $a" >&2; exit 2 ;;
  esac
done

DOCKER=(docker)
docker info >/dev/null 2>&1 || DOCKER=(sudo docker)

env_value() { # file key
  [[ -f "$1" ]] || return 0
  sed -n "s/^$2=//p" "$1" | tail -n 1
}
HOST_URL="$(env_value "$STACKS_DIR/.env" HOST_URL)"
ADMIN_IP="$(env_value "$STACKS_DIR/.env" ADMIN_BIND_IP)"
GATEWAY="$(ip route 2>/dev/null | awk '/^default/ {print $3; exit}' || true)"

installed=()
for d in "$STACKS_DIR"/*/; do
  if [[ -f "$d/compose.yaml" ]]; then installed+=("$(basename "$d")"); fi
done

# The *arr apps create their own API key on first start.
api_key() {
  local f="$STACKS_DIR/$1/config/config.xml" i
  [[ -f "$STACKS_DIR/$1/compose.yaml" ]] || return 0
  for ((i = 0; i < ${KEY_WAIT:-30}; i++)); do
    if grep -q '<ApiKey>..*</ApiKey>' "$f" 2>/dev/null; then
      sed -n 's:.*<ApiKey>\(.*\)</ApiKey>.*:\1:p' "$f" | head -n 1
      return 0
    fi
    sleep 2
  done
  echo "No API key from $1 yet. Run this script again once it is up." >&2
}

echo "Waiting for Homarr..."
ready=0
for ((i = 0; i < 90; i++)); do
  if "${DOCKER[@]}" exec "$CONTAINER" node -e '
    const D = require("/app/node_modules/better-sqlite3");
    const d = new D("/appdata/db/db.sqlite", { readonly: true });
    const ok = d.prepare("select 1 from \"group\" where name = ?").get("everyone") && d.prepare("select 1 from serverSetting where setting_key = ?").get("board");
    process.exit(ok ? 0 : 1)' >/dev/null 2>&1; then ready=1; break; fi
  sleep 2
done
[[ "$ready" -eq 1 ]] || { echo "Homarr is not ready. Check: docker logs $CONTAINER" >&2; exit 1; }

{
  echo "REPLACE=$REPLACE"
  echo "PUBLIC=$PUBLIC"
  echo "INSTALLED=$(IFS=,; echo "${installed[*]}")"
  echo "HOST_URL=$HOST_URL"
  echo "HOST_URL_HTTPS=${HOST_URL/#http:/https:}"
  echo "ADMIN_URL=http://${ADMIN_IP:-127.0.0.1}"
  echo "GATEWAY=${GATEWAY:-192.168.1.1}"
  for app in sonarr radarr lidarr prowlarr; do
    echo "${app^^}_API_KEY=$(api_key "$app")"
  done
  echo "HOMARR_ADMIN_PASSWORD=$(env_value "$HERE/.env" HOMARR_ADMIN_PASSWORD)"
  echo "PIHOLE_PASSWORD=$(env_value "$STACKS_DIR/pihole/.env" PIHOLE_PASSWORD)"
  if [[ -f "$HERE/integrations.env" ]]; then grep -E '^[A-Z_]+=.' "$HERE/integrations.env" || true; fi
  echo "---TEMPLATE---"
  cat "$HERE/board-template.json"
} | "${DOCKER[@]}" exec -i "$CONTAINER" node -e "$(cat "$HERE/seed-board.js")"
