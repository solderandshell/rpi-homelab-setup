#!/usr/bin/env bash
# Hardlink finished audiobooks from torrents/books into media/audiobooks
# so removing a torrent never touches your Audiobookshelf library.
set -euo pipefail

DATA_DIR="${DATA_DIR:-/srv/data}"
SRC="$DATA_DIR/torrents/books"
DST="$DATA_DIR/media/audiobooks"

[[ -d "$SRC" ]] || exit 0
mkdir -p "$DST"
cp -rln "$SRC"/. "$DST"/ 2>/dev/null || true
