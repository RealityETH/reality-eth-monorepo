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
# After a dump passes verification it is also published as a single "latest.dump" in a
# web-served directory, for a standby box to pull over HTTPS (see pull-backup.sh and
# SETUP.md "Off-site sync"). Only the latest is kept there, and it is swapped in
# atomically (rename(2)), so nginx never serves a half-written file. Set INDEXER_SERVE_DIR
# to an empty string to disable publishing.
#
#   ./scripts/backup-db.sh
#
# Overridable via env:
#   INDEXER_BACKUP_DIR   where backups are written (default ~/backups/indexer-db)
#   INDEXER_BACKUP_KEEP  how many recent backups of each kind to retain (default 7)
#   INDEXER_SERVE_DIR    web-served dir for latest.dump (default $INDEXER_BACKUP_DIR/served;
#                        empty = don't publish). Must be readable by the nginx user.

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
INDEXER_DIR="$(dirname "$HERE")"              # packages/indexer
ENV_FILE="$INDEXER_DIR/.env.local"
BACKUP_DIR="${INDEXER_BACKUP_DIR:-$HOME/backups/indexer-db}"
KEEP="${INDEXER_BACKUP_KEEP:-7}"
SERVE_DIR="${INDEXER_SERVE_DIR-$BACKUP_DIR/served}"   # single-hyphen: unset -> default, empty -> off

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

# Publish the just-verified dump as the single "latest.dump" in a web-served dir, for a
# disk-constrained standby to pull over HTTPS. Only the latest is kept here; history
# lives in $BACKUP_DIR. The swap is atomic: we write a temp file on the same filesystem
# and rename(2) it over latest.dump, so a reader (nginx) sees either the old whole file
# or the new whole file, never a partial one.
if [ -n "$SERVE_DIR" ]; then
    mkdir -p "$SERVE_DIR"
    rm -f "$SERVE_DIR"/.latest.dump.*      # clear any temp left by a crashed earlier run
    SERVE_TMP="$SERVE_DIR/.latest.dump.$$"
    # Copy to a temp file on the same filesystem, then rename(2) it over latest.dump.
    # The copy is a distinct inode, so the rename is a clean atomic swap with no aliasing.
    cp -f "$OUT" "$SERVE_TMP"
    chmod 644 "$SERVE_TMP"                 # nginx (www-data) must read it; dump is public chain data
    mv -f "$SERVE_TMP" "$SERVE_DIR/latest.dump"   # atomic replace
    echo "Published $SERVE_DIR/latest.dump (for standby pull)"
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
