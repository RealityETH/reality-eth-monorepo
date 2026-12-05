#!/bin/bash

# Pull the latest indexer DB dump from the primary box over HTTPS (basic auth) onto a
# standby. Keeps only the latest dump (the standby is disk-constrained), verifies it is
# readable before trusting it, and swaps it into place atomically (rename(2)) so a crash
# mid-download never leaves a corrupt latest.dump.
#
# Pull only — it does NOT restore into Postgres unless you ask it to (RESTORE_AFTER_PULL=1).
# Restoring is the heavier step and is destructive to the target DB, so it is opt-in.
#
#   ./scripts/pull-backup.sh
#
# Config (env; a systemd unit's EnvironmentFile is the intended home for the secret):
#   PRIMARY_BACKUP_URL    https URL of latest.dump on the primary        (required)
#   PRIMARY_BACKUP_AUTH   "user:password" for HTTP basic auth            (required)
#   PULL_DEST_DIR         where to keep the pulled dump (default ~/backups/indexer-db)
#   PRIMARY_CA_CERT       CA/cert bundle to validate the primary (optional; --cacert)
#   RESTORE_AFTER_PULL    1 = pg_restore the pulled dump into DATABASE_URL after pulling
#   DATABASE_URL          target DB for the restore; if unset, read from ../.env.local
#                         (only consulted when RESTORE_AFTER_PULL=1)

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
INDEXER_DIR="$(dirname "$HERE")"              # packages/indexer
DEST_DIR="${PULL_DEST_DIR:-$HOME/backups/indexer-db}"

: "${PRIMARY_BACKUP_URL:?set PRIMARY_BACKUP_URL to the https latest.dump URL}"
: "${PRIMARY_BACKUP_AUTH:?set PRIMARY_BACKUP_AUTH to user:password for basic auth}"

mkdir -p "$DEST_DIR"
TMP="$DEST_DIR/.latest.dump.$$"
cleanup() { rm -f "$TMP"; }
trap cleanup EXIT

# curl config via stdin (-K -) so the password never appears in argv / `ps` output.
# --proto =https and --tlsv1.2 refuse any downgrade to plaintext or old TLS.
CURL_OPTS=(--fail --silent --show-error --location --proto '=https' --tlsv1.2)
[ -n "${PRIMARY_CA_CERT:-}" ] && CURL_OPTS+=(--cacert "$PRIMARY_CA_CERT")

echo "Fetching $PRIMARY_BACKUP_URL ..."
printf 'user = "%s"\nurl = "%s"\n' "$PRIMARY_BACKUP_AUTH" "$PRIMARY_BACKUP_URL" \
    | curl "${CURL_OPTS[@]}" -K - -o "$TMP"

[ -s "$TMP" ] || { echo "ERROR: downloaded file is empty" >&2; exit 1; }

# Trust nothing we can't read back as a dump.
if ! pg_restore --list "$TMP" >/dev/null 2>&1; then
    echo "ERROR: downloaded file failed verification (pg_restore --list)" >&2
    exit 1
fi

chmod 600 "$TMP"
mv -f "$TMP" "$DEST_DIR/latest.dump"          # atomic replace of the kept copy
trap - EXIT
echo "Pulled $DEST_DIR/latest.dump ($(du -h "$DEST_DIR/latest.dump" | cut -f1))"

if [ "${RESTORE_AFTER_PULL:-0}" = "1" ]; then
    if [ -z "${DATABASE_URL:-}" ]; then
        ENV_FILE="$INDEXER_DIR/.env.local"
        [ -f "$ENV_FILE" ] || { echo "ERROR: RESTORE_AFTER_PULL=1 but no DATABASE_URL and no $ENV_FILE" >&2; exit 1; }
        DATABASE_URL="$(grep -m1 '^DATABASE_URL=' "$ENV_FILE" | cut -d= -f2- | tr -d '"')"
    fi
    [ -n "$DATABASE_URL" ] || { echo "ERROR: DATABASE_URL not set" >&2; exit 1; }
    echo "Restoring into the target database (--clean --if-exists) ..."
    # --clean --if-exists drops existing objects first so the restore replaces current
    # contents. The role + database themselves must already exist (see SETUP.md restore).
    pg_restore --clean --if-exists --no-owner -d "$DATABASE_URL" "$DEST_DIR/latest.dump"
    echo "Restore complete."
fi
