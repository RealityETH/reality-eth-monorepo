#!/bin/bash

# Back up the custom indexer's PostgreSQL database — the reality.* schema in the
# database historically named "ponder" (see sync.js / .env.local DATABASE_URL).
#
# Produces a compressed, custom-format dump (pg_dump -Fc) that pg_restore can
# read and restore selectively. Output goes OUTSIDE the web-served repo tree.
#
#   ./scripts/backup-db.sh
#
# Overridable via env:
#   INDEXER_BACKUP_DIR   where dumps are written (default ~/backups/indexer-db)
#   INDEXER_BACKUP_KEEP  how many recent dumps to retain (default 7)

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
INDEXER_DIR="$(dirname "$HERE")"              # packages/indexer
ENV_FILE="$INDEXER_DIR/.env.local"
BACKUP_DIR="${INDEXER_BACKUP_DIR:-$HOME/backups/indexer-db}"
KEEP="${INDEXER_BACKUP_KEEP:-7}"

[ -f "$ENV_FILE" ] || { echo "ERROR: $ENV_FILE not found" >&2; exit 1; }
DB_URL="$(grep -m1 '^DATABASE_URL=' "$ENV_FILE" | cut -d= -f2- | tr -d '"')"
[ -n "$DB_URL" ] || { echo "ERROR: DATABASE_URL not set in $ENV_FILE" >&2; exit 1; }

mkdir -p "$BACKUP_DIR"
TS="$(date +%Y%m%d-%H%M%S)"
OUT="$BACKUP_DIR/ponder-$TS.dump"

echo "Dumping database to $OUT ..."
# --no-owner / --no-privileges keep the dump portable (restores without needing
# the exact roles to exist on the target cluster).
pg_dump --format=custom --no-owner --no-privileges --file="$OUT" "$DB_URL"
echo "Wrote $OUT ($(du -h "$OUT" | cut -f1))"

# Sanity-check the dump is readable before we trust it / prune old ones.
if pg_restore --list "$OUT" >/dev/null 2>&1; then
    echo "Verify: OK (pg_restore can read the dump)"
else
    echo "ERROR: dump failed verification (pg_restore --list)" >&2
    exit 1
fi

# Retention: keep the newest $KEEP dumps, remove older ones.
mapfile -t OLD < <(ls -1t "$BACKUP_DIR"/ponder-*.dump 2>/dev/null | tail -n +$((KEEP + 1)))
for f in "${OLD[@]:-}"; do
    [ -n "$f" ] || continue
    echo "Pruning old backup: $f"
    rm -f "$f"
done

echo "Current backups in $BACKUP_DIR:"
ls -1sh "$BACKUP_DIR"/ponder-*.dump 2>/dev/null || true
