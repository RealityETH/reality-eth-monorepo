# Indexer setup

The custom indexer replaces Ponder's built-in event-fetching with a faster, chain-aware sync process. It consists of three Node.js scripts (`sync.js`, `serve.js`, `log-watcher.js`) that together form the full indexing and serving stack.

See `packages/ponder/README.md` for a high-level architecture overview.

## Prerequisites

- Node.js 18+ (this box runs v22 via nvm)
- PostgreSQL 14+ (same instance used by Ponder)
- RPC URLs for each chain set in `packages/indexer/.env.local`
- nginx proxying `/graphql` to the GraphQL server (port 42070)

## Installing prerequisites (fresh Ubuntu 22.04 server)

Skip this if the packages are already present. Run as a sudo-capable user. The examples
throughout assume a non-root service user named `rcdev` that owns and runs the indexer —
create one (`sudo adduser rcdev`) if it doesn't exist, and adjust the username/paths (and
the `User=` line in the systemd units) if you use a different name.

```bash
# System packages: PostgreSQL (server + client: psql / pg_dump / pg_restore), nginx, git,
# and build tools in case an npm dependency needs to compile a native module.
sudo apt-get update
sudo apt-get install -y postgresql nginx git build-essential python3 curl ca-certificates

# certbot via snap — the apt build (1.21) is too old to issue the bare-IP cert (see the
# pinned-IP section); the snap also provides the --nginx plugin for the DNS vhost.
sudo snap install --classic certbot
sudo ln -sf /snap/bin/certbot /usr/bin/certbot

# Node.js via nvm, AS the service user (the systemd units reference an nvm node path).
sudo -iu rcdev bash <<'EOF'
curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.1/install.sh | bash
export NVM_DIR="$HOME/.nvm"; . "$NVM_DIR/nvm.sh"
nvm install 22          # must match the version pinned in the .service files
node --version
EOF
```

Ubuntu 22.04 ships PostgreSQL 14 and starts it automatically (`systemctl status
postgresql`). The `postgres` superuser used by the restore steps (`sudo -u postgres`)
exists out of the box via peer auth.

> **Node version must match the service files.** The three `*.service` files hard-code an
> nvm path like `/home/rcdev/.nvm/versions/node/vX.Y.Z/bin/node`. Install that exact
> version with `nvm install`, or edit the `ExecStart`/`PATH` lines to match what you
> installed — otherwise the services won't start.

## 1. Database schema

If starting from a fresh database, apply the schema:

```bash
psql "$DATABASE_URL" -f schema.sql
```

`schema.sql` creates the `reality` schema with tables for questions, responses, templates, claims, and sync state. It is safe to run on an existing database (all statements use `CREATE TABLE IF NOT EXISTS`).

## 2. Seed initial data (optional)

The seed script pre-populates the sparse block index from block explorer APIs before the first sync. This avoids expensive full-range `eth_getLogs` scans on first run.

```bash
node seed.js <chain_id>
# e.g. node seed.js 137   (polygon)
```

You can also run `fetch-event-blocks.js` directly for any chain:

```bash
node ../ponder/scripts/fetch-event-blocks.js polygon
```

## 3. Start the indexer

```bash
node sync.js
```

`sync.js` reads RPC URLs from `packages/indexer/.env.local`, writes a PID file at `sync.pid`, and starts syncing all configured chains. On startup it refreshes the sparse block index for every currently-active chain before syncing.

## 3b. Start the GraphQL server

```bash
node serve.js          # default port 42070
PORT=42071 node serve.js  # custom port
```

`serve.js` exposes the same GraphQL API as native `ponder serve`, but reads from the `reality.*` tables written by `sync.js` instead of ponder's internal `public.{hash}__*` tables. It imports ponder's schema builder and GraphQL middleware from `packages/ponder/node_modules/@ponder/core`, so no extra dependencies are needed.

This is the recommended GraphQL server for production. The native ponder alternative (`packages/ponder/reality-eth-ponder.service`) reads from ponder's own tables and should not be run at the same time as `serve.js` on the same port.

Relevant environment variables (set in `.env.local`):

| Variable | Default | Description |
|---|---|---|
| `POLL_MS` | 30000 | How often (ms) active chains are polled |
| `LAZY_INTERVAL_MS` | 21600000 | How often (ms) lazy chains are synced (default 6 h) |
| `BATCH_SIZE_{chainId}` | per-chain default | Override `eth_getLogs` range size for a specific chain |
| `PONDER_RPC_URL_{chainId}_LOCAL` | — | Local node URL tried first; fallback on network errors only |
| `SPARSE_DELAY_{chainId}` | 0 | ms delay between per-block sparse fetches (throttle slow endpoints) |
| `BATCH_DELAY_{chainId}` | 0 | ms delay between `eth_getLogs` range batches |
| `LOCAL_TIMEOUT_MS` | 120000 | Abort timeout for localhost RPC requests (handles HDD stalls) |

## 4. Start the log watcher

```bash
node log-watcher.js
```

The log watcher tails the nginx access log, detects which chain IDs are being queried, and writes `sync-config.json` when a chain's mode should change. It then sends `SIGHUP` to `sync.js` so it reloads config without restarting.

### watcher-config.json

```json
{
  "log_path": "/path/to/logs/graphql-access.log",
  "always_active_chains": [1, 100],
  "active_duration_hours": 2,
  "min_requests_to_activate": 1,
  "min_distinct_ips": 1,
  "window_minutes": 60
}
```

| Field | Description |
|---|---|
| `always_active_chains` | Chain IDs that are always in active mode (mainnet, Gnosis) |
| `active_duration_hours` | How long a chain stays active after the last qualifying request |
| `min_requests_to_activate` | Minimum requests in the window before a chain is promoted to active |
| `min_distinct_ips` | Minimum distinct source IPs (helps filter automated/griefing traffic) |
| `window_minutes` | Sliding window for the request count and IP checks |

### sync-config.json

Written at runtime by `log-watcher.js`. Do not edit by hand while the watcher is running. It is gitignored. Example:

```json
{
  "chains": {
    "1":   { "mode": "active" },
    "100": { "mode": "active" },
    "137": { "mode": "active", "active_until": 1783771098182 }
  }
}
```

Chains not listed default to lazy mode. `active_until` is a millisecond timestamp; the watcher uses it to revert chains to lazy on expiry, and `sync.js` ignores it (mode is what matters).

## 5. nginx config

The nginx location block must:

1. Strip the optional chain-ID suffix before proxying (Ponder only listens on `/graphql`)
2. Write to a dedicated access log the watcher can read

```nginx
location ~ ^/graphql(?:/([\d,]+))?$ {
    rewrite ^/graphql(?:/[\d,]+)?$ /graphql break;
    proxy_pass http://127.0.0.1:42070;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    access_log /srv/rcdev/reality-eth-design/packages/indexer/logs/graphql-access.log;
}
```

The chain IDs in URLs like `/graphql/1,100` are extracted by the log watcher from this log. The rewrite strips them before they reach Ponder.

### Log file permissions

nginx writes as `www-data`. The log-watcher reads as the indexer user (`rcdev`). Set up permissions once:

```bash
sudo chown www-data:rcdev /srv/rcdev/reality-eth-design/packages/indexer/logs
sudo chmod 750 /srv/rcdev/reality-eth-design/packages/indexer/logs
sudo touch /srv/rcdev/reality-eth-design/packages/indexer/logs/graphql-access.log
sudo chown www-data:rcdev /srv/rcdev/reality-eth-design/packages/indexer/logs/graphql-access.log
sudo chmod 640 /srv/rcdev/reality-eth-design/packages/indexer/logs/graphql-access.log
```

Replace `rcdev` with the actual indexer user. The log is outside `/var/log/nginx/` so it is not subject to nginx's logrotate stanza.

### Reaching the indexer by a pinned IP (DNS-hijack mitigation)

`monitoring/indexer-ip.conf` serves the same `/graphql` + `/health` backend on the
box's bare public IP, so clients reach the indexer without trusting DNS. The frontend
pins `indexer.reality.gwei.name` → the IP (`PINNED_IPS` in
`packages/frontend/webroot/js/settings.js`) and connects to the IP literal, which TLS
validates against the IP in the certificate's SAN.

Let's Encrypt issues certs for bare IPs only under the **short-lived (~6-day)**
profile, validated by **http-01** (never dns-01). This needs **certbot >= 5.4.0**
(install via snap — the Ubuntu apt package is frozen at 1.21.0 and cannot do it). The
port-80 server block in `indexer-ip.conf` serves the http-01 challenge from
`/var/www/letsencrypt`; the port-443 block is commented out until the cert exists
(uncomment and reload after issuing).

Install a recent certbot first — Ubuntu 22.04 ships 1.21.0 via apt, which **cannot**
issue IP certs, so use the snap:

```bash
sudo apt-get remove -y certbot            # only if the apt build is present
sudo snap install --classic certbot
sudo ln -sf /snap/bin/certbot /usr/bin/certbot
certbot --version                          # must report >= 5.4.0
```

Issue the cert (replace the IP/email with this box's values):

```bash
sudo mkdir -p /var/www/letsencrypt
sudo certbot certonly --webroot -w /var/www/letsencrypt \
     --ip-address 141.94.131.139 \
     --preferred-profile shortlived \
     --deploy-hook "systemctl reload nginx" \
     --non-interactive --agree-tos -m you@example.com
```

The cert lands in `/etc/letsencrypt/live/141.94.131.139/`. Because it lives only ~6
days, **renewal must stay healthy** — the certbot systemd timer plus the stored
`--deploy-hook` (nginx reload) handle it unattended; if renewal stalls for ~2 days the
IP endpoint goes dark. Confirm renewal works with:

```bash
sudo certbot renew --cert-name 141.94.131.139 --dry-run
```

## Systemd

Three service files live in this directory. Install them all:

```bash
sudo cp reality-eth-indexer.service reality-eth-serve.service reality-eth-watcher.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now reality-eth-indexer reality-eth-serve reality-eth-watcher
```

| Service file | Process | Role |
|---|---|---|
| `reality-eth-indexer.service` | `sync.js` | Fetches events, writes to `reality.*` |
| `reality-eth-serve.service` | `serve.js` | GraphQL API on port 42070 |
| `reality-eth-watcher.service` | `log-watcher.js` | Watches nginx logs, signals sync.js |

Key notes:

- All three scripts read `packages/indexer/.env.local` at startup (dotenv).
- `reality-eth-watcher` declares `Requires=reality-eth-indexer` so systemd starts them in order.
- `sync.js` handles `SIGHUP` gracefully (reloads `sync-config.json`); `SIGTERM` causes a clean exit.
- `reality-eth-serve` and `packages/ponder/reality-eth-ponder` both bind port 42070 — enable only one.

## Sparse block index

`known-event-blocks.json` and `known-event-blocks-meta.json` (in `packages/ponder/`) list every block that has a reality.eth event per chain, plus a high-water mark per contract. `sync.js` uses these below the HWM to fetch only the specific blocks that had events, instead of scanning full 5000-block ranges.

The index is refreshed automatically:
- Before each 6 h lazy sync
- On each lazy→active transition (so catch-up after activation only hits real event blocks)
- On startup for every currently-active chain

To rebuild the index manually for a chain:

```bash
node ../ponder/scripts/fetch-event-blocks.js <chain_name>
# e.g. node ../ponder/scripts/fetch-event-blocks.js polygon
```

This queries block explorer APIs (Etherscan, Blockscout, etc.) and requires `ETHERSCAN_API_KEY` to be set in `.env.local`.

**BNB exception:** BscScan no longer offers a free API key, so `fetch-event-blocks.js` is skipped for `bnb`. The sparse index was seeded manually from CSV exports downloaded from BscScan in a browser. For future re-seeding, export transaction history CSVs for each contract and run:

```bash
awk -F',' 'FNR>1{gsub(/"/, "", $4); print $4}' *.csv | sort -nu > bsc_blocks.txt
```

Then add the blocks to `known-event-blocks.json` / `known-event-blocks-meta.json` by hand or via a one-off script.

## One-shot mode

To sync specific chains and exit (without starting the daemon or writing a PID file):

```bash
node sync.js <chain> [<chain2> ...]
# e.g. node sync.js sepolia mainnet
```

To refresh the sparse index first, then sync (recommended when a chain's HWM is far behind the current tip):

```bash
node sync.js --refresh <chain> [<chain2> ...]
# e.g. node sync.js --refresh arbitrum optimism
```

Without `--refresh`, everything above the stored HWM is scanned in full `eth_getLogs` ranges. With `--refresh`, the HWM is advanced to the current tip via the block explorer API first, so only the short tail needs range scanning.

## Backup & restore

The repo + `schema.sql` describe how to *build* a fresh indexer. To stand up a working
copy (e.g. on a standby box) without re-indexing every chain from scratch, you also need
state that is **not in git**.

### What to back up (not in git)

| What | Where | Why |
|---|---|---|
| **PostgreSQL data** | the DB named in `DATABASE_URL` (localhost); the indexer uses the `reality` schema | the indexed events themselves — not in the repo at all. Rebuilding means re-scanning every chain (days of RPC calls), and BNB cannot be re-seeded from a free API |
| **`.env.local`** | `packages/indexer/.env.local` | RPC URLs, Alchemy/Infura/Etherscan keys, `DATABASE_URL` — hand-assembled secrets |
| **`.telegram.env`** | `packages/indexer/monitoring/.telegram.env` | healthcheck alert credentials (only needed if you want alerting) |
| Live sparse index *(optional)* | `known-event-blocks.runtime.json`, `known-event-blocks-meta.runtime.json` | more current than the tracked seed; optional, because the tracked `known-event-blocks.json` / `-meta.json` bootstrap all chains (BNB included) |

Everything else (`node_modules/`, `generated/`, `*.log`, `sync.pid`, `sync-config.json`)
is reproducible and need not be backed up.

### Making a backup

`scripts/backup-db.sh` does both halves — it dumps the database and bundles the
secret/state files into a paired tarball, verifies the dump, and keeps the newest 7 of
each:

```bash
cd packages/indexer
./scripts/backup-db.sh
```

Output lands in `~/backups/indexer-db/` (override with `INDEXER_BACKUP_DIR`):

- `ponder-<timestamp>.dump` — whole-database, custom-format dump (`pg_dump -Fc`)
- `indexer-state-<timestamp>.tgz` — `.env.local`, `monitoring/.telegram.env`, and the
  runtime sparse index; written `chmod 600` because it holds secrets

**Copy both off-box.** On-box backups don't survive losing the box.

### Restoring onto a new box

0. **Install the OS prerequisites** — PostgreSQL, nginx, git, Node (nvm), certbot — see
   [Installing prerequisites (fresh Ubuntu 22.04 server)](#installing-prerequisites-fresh-ubuntu-2204-server).

1. **Clone the repo** at the same branch and install deps in **both** packages — `serve.js`
   imports `@ponder/core` from ponder's `node_modules`:

   ```bash
   git clone <repo> reality-eth-design && cd reality-eth-design
   (cd packages/ponder  && npm install)
   (cd packages/indexer && npm install)
   ```

2. **Restore secrets + runtime state:**

   ```bash
   tar xzf ~/backups/indexer-db/indexer-state-<timestamp>.tgz -C packages/indexer
   ```

3. **Recreate the database.** The dump holds only the database *contents* (schemas +
   data) — **not** the Postgres role or the database itself, and grants are stripped
   (`--no-owner --no-privileges`). So create the login role named in `DATABASE_URL` and a
   database owned by it first, then restore **as that role** so it ends up owning
   everything it needs:

   ```bash
   set -a; . packages/indexer/.env.local; set +a    # DATABASE_URL -> user/pass/dbname
   sudo -u postgres psql -c "CREATE ROLE <user> LOGIN PASSWORD '<pass>';"
   sudo -u postgres createdb -O <user> <dbname>      # names must match DATABASE_URL
   pg_restore -d "$DATABASE_URL" --no-owner ~/backups/indexer-db/ponder-<timestamp>.dump
   ```

   (Restoring as a superuser instead leaves objects owned by that superuser; since grants
   were stripped, the app's `<user>` could then fail to read them — hence restore *as* the
   app role.) Do **not** pre-apply `schema.sql`: the dump already carries the schema DDL.

   With no dump, create the role + empty database as above, then apply the schema and let
   the indexer re-index from the tracked sparse seed (slow, but works):

   ```bash
   psql "$DATABASE_URL" -f packages/indexer/schema.sql
   ```

4. **Install the systemd units** (see [Systemd](#systemd)) and start them. The `.service`
   files pin an nvm node path in `ExecStart`/`PATH` — install that node version (or edit
   the path to match the box), or the service won't start.

5. **nginx + certs:** copy `monitoring/indexer.reality.gwei.name.conf` (and, for the
   pinned IP, `monitoring/indexer-ip.conf`) into `sites-available`, enable them, and issue
   certs. Reissue rather than copy `/etc/letsencrypt` — use the IP-cert steps above and
   the DNS vhost's normal certbot flow.

### Caveat: a new box has a new IP

The pinned-IP cert and the frontend `PINNED_IPS` map are tied to `141.94.131.139`. On a
different box you must: reissue the IP cert for the new address; update `server_name` and
the `ssl_certificate` paths in `indexer-ip.conf`; and change `PINNED_IPS` in
`packages/frontend/webroot/js/settings.js` (then bump its `?v=` in `index.html`). Until
that is done, clients reach the standby only via the DNS vhost
(`indexer.reality.gwei.name`).

## Off-site sync (standby pulls the latest dump)

To keep a standby box current without re-indexing, have the **standby pull** the latest
dump from the primary over HTTPS. The direction matters for security: the pulling box
holds a credential *to* the primary, but the primary holds **no** credential pointing at
the standby — so a compromise of the exposed primary can't pivot outward, and the
credential only ever grants *read of one file over nginx*, never a shell.

```
  primary                                   standby
  ┌─────────────────────────┐   HTTPS GET   ┌──────────────────────────┐
  │ backup-db.sh             │   basic auth  │ pull-backup.sh (timer)   │
  │  dump + verify           │◄──────────────│  fetch → verify → swap   │
  │  publish served/latest.  │   latest.dump │  keep only latest.dump   │
  │  dump (atomic)           │──────────────►│  (optional: restore)     │
  └─────────────────────────┘               └──────────────────────────┘
```

Only the **DB dump** is synced this way (public blockchain data). The secret/state
tarball changes rarely — move `indexer-state-*.tgz` by hand on the rare occasions a key
or password changes; keep it out of the web-served directory.

### On the primary: publish the latest dump

`backup-db.sh` already publishes each verified dump as a single `latest.dump` in
`$INDEXER_SERVE_DIR` (default `~/backups/indexer-db/served/`). Only the latest is kept
there, and it is swapped in with `rename(2)`, so nginx never serves a half-written file.

Point `INDEXER_SERVE_DIR` at a directory the nginx user (`www-data`) can traverse and
read — a path under `$HOME` usually can't be (nginx lacks `x` on the home dir). A
dedicated dir is cleanest:

```bash
sudo install -d -o rcdev -g www-data -m 750 /var/www/indexer-backup
# then run backups with:  INDEXER_SERVE_DIR=/var/www/indexer-backup ./scripts/backup-db.sh
# (set it in the backup's systemd unit / cron so it's used every run)
```

The auth-protected, TLS-only, IP-locked `location = /backup/latest.dump` already lives
in the tracked vhost `monitoring/indexer.reality.gwei.name.conf`, with the standby IP as
an RFC-5737 placeholder (`203.0.113.4`). Install it by copying the tracked file over the
live one, substituting the standby's real public IP in the same step:

```bash
sudo sed 's/203\.0\.113\.4/<standby-public-ip>/' \
    packages/indexer/monitoring/indexer.reality.gwei.name.conf \
    > /etc/nginx/sites-available/indexer.reality.gwei.name.conf
sudo nginx -t && sudo systemctl reload nginx
```

(`sites-enabled/indexer.reality.gwei.name.conf` is a symlink to that file, so no extra
step. The rest of the vhost is unchanged, so this is a safe whole-file replace.)

Create the password (long and random — it's machine-to-machine, not for a human):

```bash
BACKUP_PW="$(openssl rand -base64 30)"
sudo sh -c "printf 'standby:%s\n' \"\$(openssl passwd -apr1 '$BACKUP_PW')\" > /etc/nginx/indexer-backup.htpasswd"
sudo chmod 640 /etc/nginx/indexer-backup.htpasswd
sudo chown root:www-data /etc/nginx/indexer-backup.htpasswd
sudo nginx -t && sudo systemctl reload nginx
echo "standby auth = standby:$BACKUP_PW"   # put this in the standby's env file, then clear scrollback
```

> Using the DNS vhost (stable cert) is simplest for server-to-server pulls. You *can*
> serve it from the pinned-IP vhost instead to avoid trusting DNS, but that cert is
> short-lived (~6 days) and tied to the IP — only worth it if you want the no-DNS
> property here too.

### On the standby: pull on a timer

`scripts/pull-backup.sh` fetches `latest.dump`, verifies it with `pg_restore --list`,
and atomically replaces its single kept copy. The password is read from an env file and
passed to curl via stdin, so it never shows up in `ps`. Install the unit + timer:

```bash
sudo cp reality-eth-pull-backup.service reality-eth-pull-backup.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now reality-eth-pull-backup.timer
```

Create `/etc/reality-eth-pull.env` (root-owned, `chmod 600` — it holds the password):

```ini
PRIMARY_BACKUP_URL=https://indexer.reality.gwei.name/backup/latest.dump
PRIMARY_BACKUP_AUTH=standby:<the-password-from-above>
# RESTORE_AFTER_PULL=1     # uncomment to pg_restore into the local DB after each pull
# PULL_DEST_DIR=/home/rcdev/backups/indexer-db
```

Test it once and check the timer:

```bash
sudo systemctl start reality-eth-pull-backup.service   # one immediate pull
cat packages/indexer/pull-backup.log
systemctl list-timers reality-eth-pull-backup.timer
```

### Restoring from the pulled dump

The pull keeps `latest.dump` ready but does **not** touch Postgres by default. To apply
it (replacing current contents), either set `RESTORE_AFTER_PULL=1` in the env file, or
restore by hand — the role and database must already exist (see
[Restoring onto a new box](#restoring-onto-a-new-box) step 3 for first-time creation):

```bash
pg_restore --clean --if-exists --no-owner -d "$DATABASE_URL" ~/backups/indexer-db/latest.dump
```
