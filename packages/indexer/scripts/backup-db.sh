#!/bin/bash

# Back up the custom indexer's PostgreSQL database AND the secret/state files that
# are not in git, so a standby box can be restored from these two artifacts alone.
#
# Produces, per run (paired by timestamp), in a dir OUTSIDE the web-served repo tree:
#   ponder-<ts>.dump          whole-DB custom-format dump (pg_dump -Fc) for pg_restore
#   indexer-state-<ts>.tgz    .env.local, monitoring/.telegram.env, runtime sparse index
#
# The .tgz holds secrets, so it is written chmod 600. Both must be copied off-box to
# actually protect against losing this machine.
#
#   ./scripts/backup-db.sh
#
# Overridable via env:
#   INDEXER_BACKUP_DIR   where backups are written (default ~/backups/indexer-db)
#   INDEXER_BACKUP_KEEP  how many recent backups of each kind to retain (default 7)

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

# Secrets + live runtime state (small, not in git). Paired with the dump by
# timestamp. .env.local always exists (checked above); the rest are best-effort.
STATE_OUT="$BACKUP_DIR/indexer-state-$TS.tgz"
STATE_FILES=()
for f in .env.local monitoring/.telegram.env \
         known-event-blocks.runtime.json known-event-blocks-meta.runtime.json; do
    [ -e "$INDEXER_DIR/$f" ] && STATE_FILES+=("$f")
done
echo "Archiving ${#STATE_FILES[@]} state file(s) to $STATE_OUT ..."
tar czf "$STATE_OUT" -C "$INDEXER_DIR" "${STATE_FILES[@]}"
chmod 600 "$STATE_OUT"   # holds secrets
echo "Wrote $STATE_OUT ($(du -h "$STATE_OUT" | cut -f1))"

# Retention: keep the newest $KEEP of each kind, remove older ones.
for pat in 'ponder-*.dump' 'indexer-state-*.tgz'; do
    mapfile -t OLD < <(ls -1t "$BACKUP_DIR"/$pat 2>/dev/null | tail -n +$((KEEP + 1)))
    for f in "${OLD[@]:-}"; do
        [ -n "$f" ] || continue
        echo "Pruning old backup: $f"
        rm -f "$f"
    done
done

echo "Current backups in $BACKUP_DIR:"
ls -1sh "$BACKUP_DIR"/ponder-*.dump "$BACKUP_DIR"/indexer-state-*.tgz 2>/dev/null || true
