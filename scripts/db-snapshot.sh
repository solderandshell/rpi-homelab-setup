#!/usr/bin/env bash
# Take consistent online backups of SQLite databases inside STACKS_DIR
# using `sqlite3 .backup` so containers don't have to be stopped.
set -euo pipefail

STACKS_DIR="${STACKS_DIR:-/opt/stacks}"
DBSNAP_DIR="${DBSNAP_DIR:-/opt/stacks-dbsnap}"

command -v sqlite3 >/dev/null 2>&1 || { echo "sqlite3 is required" >&2; exit 1; }
mkdir -p "$DBSNAP_DIR"

count=0
while IFS= read -r -d '' db; do
  rel="${db#"$STACKS_DIR"/}"
  case "$rel" in
    backup/*|*/cache/*) continue ;;
  esac
  # Skip non-SQLite files that happen to end in .db
  if ! head -c 16 "$db" 2>/dev/null | grep -q "SQLite format 3"; then
    continue
  fi
  dest="$DBSNAP_DIR/$rel"
  mkdir -p "$(dirname "$dest")"
  tmp="$dest.tmp"
  if sqlite3 "$db" ".timeout 5000" ".backup '$tmp'"; then
    mv -f "$tmp" "$dest"
    count=$((count + 1))
  else
    rm -f "$tmp"
    echo "WARN: backup failed for $rel" >&2
  fi
done < <(find "$STACKS_DIR" -type f \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \) -print0)

echo "Snapshotted $count SQLite database(s) into $DBSNAP_DIR."
