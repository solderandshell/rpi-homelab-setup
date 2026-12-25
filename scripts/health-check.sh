#!/usr/bin/env bash
# Basic read-only health check for the homelab host.
# Sends an ntfy alert only if NTFY_URL is set and something needs attention.
set -euo pipefail

BACKUP_DIR="${BACKUP_DIR:-/mnt/backup}"
NTFY_URL="${NTFY_URL:-}"
MAX_TEMP_C="${MAX_TEMP_C:-80}"
MIN_FREE_PCT="${MIN_FREE_PCT:-10}"

alerts=()

if [[ -r /sys/class/thermal/thermal_zone0/temp ]]; then
  temp_c="$(awk '{printf "%d", $1/1000}' /sys/class/thermal/thermal_zone0/temp)"
  if (( temp_c >= MAX_TEMP_C )); then
    alerts+=("High CPU temperature: ${temp_c} C")
  fi
fi

if command -v vcgencmd >/dev/null 2>&1; then
  thr="$(vcgencmd get_throttled 2>/dev/null | awk -F= '{print $2}')"
  if [[ -n "$thr" && "$thr" != "0x0" ]]; then
    alerts+=("Throttle register is $thr")
  fi
fi

free_pct="$(df -P / | awk 'NR==2 {gsub(/%/,"",$5); print 100-$5}')"
if [[ -n "$free_pct" ]] && (( free_pct < MIN_FREE_PCT )); then
  alerts+=("Low root disk space: ${free_pct}% free")
fi

if [[ -d "$BACKUP_DIR" ]]; then
  newest="$(find "$BACKUP_DIR" -maxdepth 1 -name 'homelab-*.tar.gz' -mtime -2 | head -n 1 || true)"
  if [[ -z "$newest" ]]; then
    alerts+=("No backup archive newer than 48h in $BACKUP_DIR")
  fi
fi

if command -v docker >/dev/null 2>&1; then
  unhealthy="$(docker ps --filter health=unhealthy --format '{{.Names}}' | paste -sd ', ' - || true)"
  if [[ -n "$unhealthy" ]]; then
    alerts+=("Unhealthy container(s): $unhealthy")
  fi
fi

if (( ${#alerts[@]} == 0 )); then
  echo "OK: host, disk, backups and containers look healthy."
  exit 0
fi

msg="$(printf '%s
' "${alerts[@]}")"
echo "$msg"
if [[ -n "$NTFY_URL" ]]; then
  curl -fsS -m 10 -H "Title: Homelab health alert" -H "Priority: 4" -d "$msg" "$NTFY_URL" >/dev/null || true
fi
exit 1
