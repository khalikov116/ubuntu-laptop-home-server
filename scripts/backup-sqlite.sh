#!/usr/bin/env bash
set -euo pipefail

# Hot-backup a live SQLite database (safe with WAL mode) and keep the last 14 days.
DB_PATH="${DB_PATH:-$HOME/app-server/nutripulse.db}"
BACKUP_DIR="${BACKUP_DIR:-$HOME/backups/sqlite}"
KEEP_DAYS="${KEEP_DAYS:-14}"

if [ ! -f "$DB_PATH" ]; then
  echo "Database file not found: $DB_PATH" >&2
  exit 1
fi

mkdir -p "$BACKUP_DIR"
STAMP="$(date +%Y-%m-%d_%H-%M-%S)"
OUT_FILE="$BACKUP_DIR/$(basename "$DB_PATH" .db)-$STAMP.db"

sqlite3 "$DB_PATH" ".backup '$OUT_FILE'"
gzip -f "$OUT_FILE"

find "$BACKUP_DIR" -type f -name '*.db.gz' -mtime +"$KEEP_DAYS" -delete
echo "✅ Backup saved: ${OUT_FILE}.gz"
