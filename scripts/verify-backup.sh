#!/usr/bin/env bash
# Check the newest backup archive can be read cleanly without restoring it.
set -euo pipefail

BACKUP_DIR="${BACKUP_DIR:-/mnt/backup}"
archive="$(ls -1t "$BACKUP_DIR"/homelab-*.tar.gz 2>/dev/null | head -n 1 || true)"
if [[ -z "$archive" ]]; then
  echo "No homelab-*.tar.gz archive found in $BACKUP_DIR" >&2
  exit 1
fi
echo "Checking: $archive ($(du -h "$archive" | awk '{print $1}'))"
tar -tzf "$archive" >/dev/null
entries="$(tar -tzf "$archive" | wc -l)"
echo "OK: archive readable ($entries entries)."
