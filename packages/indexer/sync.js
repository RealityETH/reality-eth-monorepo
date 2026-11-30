// sync.js — Reality.eth event indexer: catch-up and ongoing sync.
// Reads sync state from reality.sync_state, fetches events via eth_getLogs,
// updates reality.question / response / template / claim / crowdfund tables.
import { decodeEventLog, keccak256, encodePacked } from 'viem';
import pg from 'pg';
import { readFileSync, writeFileSync, unlinkSync, existsSync } from 'fs';
import { spawn } from 'child_process';
import { fileURLToPath } from 'url';
import { dirname, join } from 'path';
import dotenv from 'dotenv';
import { createRequire } from 'module';

const __dir = dirname(fileURLToPath(import.meta.url));
dotenv.config({ path: join(__dir, '.env.local') });

// Prefix all console output with ISO timestamp.
const _log = console.log.bind(console);
const _err = console.error.bind(console);
const ts = () => new Date().toISOString();
console.log   = (...a) => _log(ts(), ...a);
console.error = (...a) => _err(ts(), ...a);

// CJS imports via createRequire (reality-eth-lib ships CommonJS)
const _require = createRequire(import.meta.url);
const { populatedJSONForTemplate } =
  _require('@reality.eth/reality-eth-lib/formatters/question.js');
const { preloadedTemplateContents } =
  _require('@reality.eth/reality-eth-lib/formatters/template.js');
const BUILTIN_TEMPLATES = preloadedTemplateContents();

const ABI = JSON.parse(
  readFileSync(join(__dir, '../contracts/abi/solc-0.8.6/RealityETH-3.2.abi.json'), 'utf8')
);

const CROWDFUND_ABI = JSON.parse(
  readFileSync(join(__dir, '../contracts/abi/solc-0.8.20/RealityETH_Crowdfund.abi.json'), 'utf8')
);

const CONTRACT_TOKEN_LOOKUP = JSON.parse(
  readFileSync(join(__dir, '../contracts/generated/contract_token_lookup.json'), 'utf8')
);

// Returns USD value scaled by 1e18 as a BigInt.
// Formula: usd_scaled = bond * round(1e18 / approx_1_usd) / 10^decimals
function bondToUsdBigInt(bondBigInt, contractAddr, chainId) {
  const byChain = CONTRACT_TOKEN_LOOKUP[String(chainId)];
  if (!byChain) return 0n;
  const info = byChain[contractAddr.toLowerCase()];
  if (!info || !info.approx_1_usd) return 0n;
  const convFactor = BigInt(Math.round(1e18 / info.approx_1_usd));
  return bondBigInt * convFactor / BigInt(10 ** info.decimals);
}

const POLL_MS            = Number(process.env.POLL_MS)            || 30_000;
const LAZY_INTERVAL_MS   = Number(process.env.LAZY_INTERVAL_MS)   || 1 * 60 * 60 * 1000;
const LOCAL_TIMEOUT_MS   = Number(process.env.LOCAL_TIMEOUT_MS)   || 120_000;
const CONFIRM_DEPTH      = Number(process.env.CONFIRM_DEPTH)      || 100;
const CONFIRM_BATCH      = Number(process.env.CONFIRM_BATCH)      || 50;
const CONFIG_PATH      = join(__dir, 'sync-config.json');
const PID_PATH         = join(__dir, 'sync.pid');

let chainModes     = {}; // chainId (number) → 'active' | 'lazy'
let lastLazySyncAt = {}; // chainId → Date.now() of last completed lazy sync
const pendingRefresh = new Set(); // chainIds needing sparse index refresh before next sync

function loadConfig() {
  try {
    const cfg  = JSON.parse(readFileSync(CONFIG_PATH, 'utf8'));
    const next = {};
    for (const [id, c] of Object.entries(cfg.chains || {})) {
      next[Number(id)] = c.mode || 'active';
    }
    for (const [id, mode] of Object.entries(next)) {
      if (mode === 'active' && chainModes[Number(id)] === 'lazy') {
        lastLazySyncAt[Number(id)] = 0; // force immediate sync on lazy→active transition
        pendingRefresh.add(Number(id));
      }
    }
    chainModes = next;
    console.log('Config loaded:', Object.entries(chainModes).map(([id, m]) => `${id}:${m}`).join(' '));
  } catch {
    // No config or parse error; all chains default to active.
  }
}

const FETCH_EVENT_BLOCKS = join(__dir, 'scripts/fetch-event-blocks.js');

const CHAIN_SPECS = JSON.parse(
  readFileSync(join(__dir, 'active-chains.json'), 'utf8')
);

// Chains whose sparse index refresh is disabled (no usable block explorer API).
// Derived from no_explorer_refresh field in supported.json via generate_indexer_config.js.
const NO_EXPLORER_REFRESH = new Set(CHAIN_SPECS.filter(s => s.noExplorerRefresh).map(s => s.name));

async function refreshSparseIndex(chain) {
  if (NO_EXPLORER_REFRESH.has(chain.name)) {
    console.log(`[${chain.name}] sparse index refresh skipped (no block explorer API)`);
    return;
  }
  console.log(`[${chain.name}] refreshing sparse index...`);
  await new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [FETCH_EVENT_BLOCKS, chain.name], {
      stdio: 'inherit',
      env: process.env,
    });
    child.on('exit', code =>
      code === 0 ? resolve() : reject(new Error(`fetch-event-blocks exited ${code}`))
    );
  });
  SPARSE = loadSparseIndex();
  console.log(`[${chain.name}] sparse index reloaded`);
}

// ── Sparse block index ─────────────────────────────────────────────────────────
// For historical ranges (below the HWM), if no known event block falls in the
// batch we skip the getLogs call entirely — avoiding ~99% of RPC calls on sparse
// chains. Above the HWM, getLogs is always called (live events not yet indexed).

// Live updates are written to gitignored *.runtime.json; the tracked
// known-event-blocks.json/-meta.json are a shipped seed. Prefer runtime, fall back to the
// seed on a fresh checkout. Promote runtime -> seed with `npm run snapshot-index`.
function sparseIndexFile(name) {
  const runtime = join(__dir, `${name}.runtime.json`);
  return existsSync(runtime) ? runtime : join(__dir, `${name}.json`);
}

function loadSparseIndex() {
  try {
    const blocks = JSON.parse(readFileSync(sparseIndexFile('known-event-blocks'), 'utf8'));
    const meta   = JSON.parse(readFileSync(sparseIndexFile('known-event-blocks-meta'), 'utf8'));
    const lowerMeta = Object.fromEntries(Object.entries(meta).map(([chain, contracts]) => [
      chain, Object.fromEntries(Object.entries(contracts).map(([a, h]) => [a.toLowerCase(), h])),
    ]));
    // Compute min HWM per chain (worst-case across contracts)
    const hwm = Object.fromEntries(
      Object.entries(meta).map(([chain, contracts]) => [
        chain, Math.min(...Object.values(contracts)),
      ])
    );
    console.log('Sparse block index loaded:', Object.entries(blocks).map(
      ([c, b]) => `${c}:${b.length}`).join(' '));
    return { blocks, hwm, meta: lowerMeta };
  } catch {
    console.log('No sparse block index found — all ranges will use getLogs');
    return { blocks: {}, hwm: {}, meta: {} };
  }
}

let SPARSE = loadSparseIndex();

// Binary search: returns all known event blocks in [from, to].
function getKnownBlocksInRange(sorted, from, to) {
  let lo = 0, hi = sorted.length;
  while (lo < hi) {
    const mid = (lo + hi) >> 1;
    if (sorted[mid] < from) lo = mid + 1; else hi = mid;
  }
  const result = [];
  for (let i = lo; i < sorted.length && sorted[i] <= to; i++) result.push(sorted[i]);
  return result;
}

// ── Chain configuration ────────────────────────────────────────────────────────
// batchSize: proven getLogs range for each chain's wide (Infura/public) URL.
// Override per chain via BATCH_SIZE_{chainId} env var.

function mkChain(id, name, batchDefault, startBlock, addresses, crowdfund) {
  const local  = process.env[`PONDER_RPC_URL_${id}_LOCAL`];
  const narrow = process.env[`PONDER_RPC_URL_${id}`];
  const wide   = process.env[`PONDER_RPC_URL_${id}_WIDE`] || narrow;
  if (!narrow) return null;
  return {
    chainId: id, name,
    narrowUrls: [local, narrow].filter(Boolean),
    wideUrls:   [local, wide].filter(Boolean),
    batchSize:   Number(process.env[`BATCH_SIZE_${id}`])   || batchDefault,
    sparseDelay: Number(process.env[`SPARSE_DELAY_${id}`]) || 0,
    batchDelay:  Number(process.env[`BATCH_DELAY_${id}`])  || 0,
    startBlock, addresses,
    crowdfund: crowdfund ?? null, // { address, startBlock } of RealityETH_Crowdfund, if deployed
  };
}

// AUTO-GENERATED from packages/contracts/generated/contracts.json via
// packages/contracts/scripts/generate_indexer_config.js — do not edit manually.
const ACTIVE_CHAINS = Object.fromEntries(
  CHAIN_SPECS
    .map(s => mkChain(s.id, s.name, s.batchSize, s.startBlock, s.addresses, s.crowdfund))
    .filter(Boolean)
    .map(c => [c.chainId, c])
);

// ── Topic filter ───────────────────────────────────────────────────────────────

const HANDLED_EVENTS = new Set([
  'LogNewTemplate', 'LogNewQuestion', 'LogNewAnswer', 'LogAnswerReveal',
  'LogNotifyOfArbitrationRequest', 'LogCancelArbitration', 'LogFinalize',
  'LogFundAnswerBounty', 'LogClaim', 'LogReopenQuestion', 'LogMinimumBond',
]);

const enc = new TextEncoder();
const TOPIC0_FILTER = ABI
  .filter(item => item.type === 'event' && HANDLED_EVENTS.has(item.name))
  .map(item => keccak256(enc.encode(
    `${item.name}(${item.inputs.map(i => i.type).join(',')})`
  )));

// RealityETH_Crowdfund: only crowdfund creation is indexed. Its other events change
// balances that the frontend reads from the contract itself.
const CROWDFUND_HANDLED_EVENTS = new Set(['CrowdfundCreated']);
TOPIC0_FILTER.push(...CROWDFUND_ABI
  .filter(item => item.type === 'event' && CROWDFUND_HANDLED_EVENTS.has(item.name))
  .map(item => keccak256(enc.encode(
    `${item.name}(${item.inputs.map(i => i.type).join(',')})`
  ))));

// ── RPC helpers ────────────────────────────────────────────────────────────────

function isNetworkError(e) {
  const m = e.message;
  return m.includes('timed out') || m.includes('fetch failed') ||
         m.includes('ECONNREFUSED') || m.includes('ECONNRESET') || m.includes('ETIMEDOUT');
}

// Per-host earliest-next-request timestamp. A 429 doubles the minimum gap and
// sets this forward, so the next call (even a different one) waits it out.
const hostThrottle = new Map(); // host → { nextAllowedMs, gapMs }

async function waitForHostThrottle(host) {
  const t = hostThrottle.get(host);
  if (!t) return;
  const wait = t.nextAllowedMs - Date.now();
  if (wait > 0) await new Promise(r => setTimeout(r, wait));
}

function onHostSuccess(host) {
  const t = hostThrottle.get(host);
  if (!t || t.gapMs <= 1000) return;
  t.successStreak = (t.successStreak ?? 0) + 1;
  if (t.successStreak >= 5) {
    t.gapMs = Math.max(1000, Math.floor(t.gapMs / 2));
    t.successStreak = 0;
  }
}

function onHost429(host) {
  const t = hostThrottle.get(host) ?? { gapMs: 1000 };
  t.gapMs = Math.min(t.gapMs * 2, 60_000); // double up to 60s
  t.nextAllowedMs = Date.now() + t.gapMs;
  t.successStreak = 0;
  hostThrottle.set(host, t);
  console.warn(`[${host}] 429 — backing off ${t.gapMs}ms (persists across calls)`);
}

// Single-URL jsonrpc call. Respects the per-host throttle state so backoff
// carries over between successive calls, not just within one retry loop.
// Applies a hard timeout to localhost requests (HDD may stall on wide ranges).
async function jsonrpcOne(url, method, params) {
  const host = new URL(url).hostname;
  const isLocal = host === 'localhost' || host === '127.0.0.1' || host === '::1';
  for (;;) {
    await waitForHostThrottle(host);
    const controller = new AbortController();
    const timer = isLocal ? setTimeout(() => controller.abort(), LOCAL_TIMEOUT_MS) : null;
    let res;
    try {
      res = await fetch(url, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }),
        signal: controller.signal,
      });
    } catch (e) {
      clearTimeout(timer);
      if (e.name === 'AbortError') throw new Error(`${method} (${host}): timed out after ${LOCAL_TIMEOUT_MS}ms`);
      throw e;
    }
    clearTimeout(timer);
    if (res.status === 429) {
      onHost429(host);
      continue;
    }
    if (!res.ok) throw new Error(`${method} (${host}): HTTP ${res.status}`);
    const body = await res.json();
    if (body.error) throw new Error(`${method} (${host}): ${body.error.code} ${body.error.message}`);
    onHostSuccess(host);
    return body.result;
  }
}

// Try each URL in order; fall back on network/timeout errors only.
// API errors (range too wide, etc.) are thrown immediately — 429s are handled
// inside jsonrpcOne via the persistent per-host throttle.
async function jsonrpc(urlOrUrls, method, params) {
  const urls = Array.isArray(urlOrUrls) ? urlOrUrls : [urlOrUrls];
  let lastError;
  for (const url of urls) {
    try {
      return await jsonrpcOne(url, method, params);
    } catch (e) {
      lastError = e;
      if (isNetworkError(e) && url !== urls[urls.length - 1]) {
        console.warn(`[${new URL(url).hostname}] ${e.message.split('\n')[0]} — trying fallback...`);
        continue;
      }
      throw e;
    }
  }
  throw lastError;
}

async function fetchLogs(chain, from, to, urls = chain.wideUrls) {
  return jsonrpc(urls, 'eth_getLogs', [{
    fromBlock: '0x' + from.toString(16),
    toBlock:   '0x' + to.toString(16),
    address:   chain.crowdfund ? [...chain.addresses, chain.crowdfund.address] : chain.addresses,
    topics:    [TOPIC0_FILTER],
  }]);
}

async function getBlockNumber(chain) {
  return parseInt(await jsonrpc(chain.narrowUrls, 'eth_blockNumber', []), 16);
}

// Fetch timestamps for a set of block numbers, 5 at a time with a delay between
// chunks to avoid bursting the shared Alchemy key across many chains at once.
async function fetchBlockTimestamps(chain, blockNums) {
  const result = {};
  for (let i = 0; i < blockNums.length; i += 5) {
    if (i > 0) await new Promise(r => setTimeout(r, 200));
    const chunk = blockNums.slice(i, i + 5);
    const blocks = await Promise.all(
      chunk.map(n => jsonrpc(chain.narrowUrls, 'eth_getBlockByNumber',
        ['0x' + n.toString(16), false]))
    );
    for (let j = 0; j < chunk.length; j++) {
      result[chunk[j]] = { ts: parseInt(blocks[j].timestamp, 16), hash: blocks[j].hash };
    }
  }
  return result;
}

// One-shot startup sweep: mark all unconfirmed processed_block rows that are already
// beyond CONFIRM_DEPTH as confirmed without any RPC calls. Handles rows that were
// inserted before the confirmed flag existed, and blocks from a long stopped period.
async function bulkConfirmOldBlocks(pool, chain) {
  let headBlock;
  try {
    headBlock = await getBlockNumber(chain);
  } catch (e) {
    console.warn(`[${chain.name}] bulkConfirmOldBlocks: failed to get head block:`, e.message);
    return;
  }
  const res = await pool.query(
    `UPDATE reality.processed_block SET confirmed = true
     WHERE chain_id = $1 AND NOT confirmed AND block_number <= $2`,
    [chain.chainId, headBlock - CONFIRM_DEPTH]
  );
  if (res.rowCount > 0)
    console.log(`[${chain.name}] Bulk-confirmed ${res.rowCount} old processed blocks`);
}

// Re-check block hashes for recently-processed blocks once they reach CONFIRM_DEPTH.
// Catches reorgs that the bond-contradiction detector and batch pre-check missed —
// e.g. a reorged template event with no subsequent answer contradiction on-chain.
async function confirmBlocks(pool, chain) {
  let headBlock;
  try {
    headBlock = await getBlockNumber(chain);
  } catch (e) {
    console.warn(`[${chain.name}] confirmBlocks: failed to get head block:`, e.message);
    return;
  }
  const confirmThrough = headBlock - CONFIRM_DEPTH;
  if (confirmThrough < 0) return;

  const rows = await pool.query(
    `SELECT block_number, block_hash FROM reality.processed_block
     WHERE chain_id = $1 AND NOT confirmed AND block_number <= $2
     ORDER BY block_number ASC LIMIT $3`,
    [chain.chainId, confirmThrough, CONFIRM_BATCH]
  );
  if (rows.rows.length === 0) return;

  const blockNums = rows.rows.map(r => Number(r.block_number));
  const blockData = await fetchBlockTimestamps(chain, blockNums);

  let mismatchBlock = null;
  for (const row of rows.rows) {
    const num = Number(row.block_number);
    if (blockData[num].hash !== row.block_hash) {
      console.warn(`[reorg] chain ${chain.chainId}: confirmation check: block ${num} hash changed — rolling back`);
      mismatchBlock = num;
      break;
    }
  }

  if (mismatchBlock !== null) {
    const client = await pool.connect();
    try {
      await client.query('BEGIN');
      await performReorgRollback(client, chain.chainId, mismatchBlock);
      await client.query('COMMIT');
      console.log(`[${chain.name}] Reorg committed via confirmation check — will re-sync from block ${mismatchBlock}`);
    } catch (e) {
      await client.query('ROLLBACK').catch(() => {});
      throw e;
    } finally {
      client.release();
    }
    return;
  }

  await pool.query(
    `UPDATE reality.processed_block SET confirmed = true
     WHERE chain_id = $1 AND block_number = ANY($2::bigint[])`,
    [chain.chainId, blockNums]
  );
  console.log(`[${chain.name}] Confirmed ${blockNums.length} blocks up to ${blockNums[blockNums.length - 1]}`);
}

// ── Question text parsing ──────────────────────────────────────────────────────

function parseQuestion(tmplText, rawData) {
  const data = (rawData || '').replace(/\x00/g, '');
  if (!tmplText) return { title: data.split('␟')[0] || null };
  try {
    const result = populatedJSONForTemplate(tmplText, data);
    return {
      title:        result.title    ?? null,
      type:         result.type     ?? null,
      category:     result.category ?? null,
      lang:         result.lang     ?? null,
      outcomes:     Array.isArray(result.outcomes) ? JSON.stringify(result.outcomes) : null,
      questionJson: JSON.stringify(result),
    };
  } catch {
    return { title: data.split('␟')[0] || null };
  }
}

// ── Reorg detection ────────────────────────────────────────────────────────────

class ReorgDetected extends Error {
  constructor(block, chainId) {
    super(`Reorg: contradiction at block ${block} on chain ${chainId}`);
    this.block   = block;
    this.chainId = chainId;
  }
}

// After rolling back responses from a reorged block, rebuild the question row
// from whatever responses remain in the DB.
async function recomputeQuestionState(db, questionId) {
  const qRow = await db.query(
    `SELECT timeout, created_block, created_timestamp, contract, chain_id, bounty FROM reality.question WHERE id = $1`,
    [questionId]
  );
  if (!qRow.rows.length) return;
  const { timeout, created_block, created_timestamp, contract, chain_id, bounty } = qRow.rows[0];

  const rRows = await db.query(`
    SELECT answer, bond, timestamp, history_hash, is_commitment, created_block, created_log_index
    FROM reality.response
    WHERE question_id = $1
    ORDER BY timestamp::numeric ASC, created_block::numeric ASC, created_log_index::numeric ASC
  `, [questionId]);

  if (rRows.rows.length === 0) {
    await db.query(`
      UPDATE reality.question SET
        current_answer                   = null,
        current_answer_bond              = 0,
        current_answer_bond_usd          = 0,
        current_answer_timestamp         = null,
        history_hash                     = null,
        last_bond                        = 0,
        cumulative_bonds                 = 0,
        cumulative_bonds_usd             = 0,
        bounty_usd                       = 0,
        answer_count                     = 0,
        scheduled_finalization_timestamp = 0,
        answer_finalized_timestamp       = null,
        arbitration_occurred             = false,
        updated_block                    = $1,
        updated_timestamp                = $2
      WHERE id = $3
    `, [created_block, created_timestamp, questionId]);
    return;
  }

  const responses = rRows.rows;
  const last = responses[responses.length - 1];
  const cumBonds = responses.reduce((s, r) => s + BigInt(r.bond), 0n).toString();
  const cumBondsUsd = responses.reduce((s, r) => s + bondToUsdBigInt(BigInt(r.bond), contract, chain_id), 0n).toString();
  const currentBondUsd = bondToUsdBigInt(BigInt(last.bond), contract, chain_id).toString();
  const bountyUsd = bondToUsdBigInt(BigInt(bounty), contract, chain_id).toString();
  const answerCount = responses.length;

  // Last non-commitment answer becomes current_answer
  let currentAnswer = null;
  for (let i = responses.length - 1; i >= 0; i--) {
    if (!responses[i].is_commitment && responses[i].answer != null) {
      currentAnswer = responses[i].answer;
      break;
    }
  }

  const schedFinal = (BigInt(last.timestamp) + BigInt(timeout)).toString();

  await db.query(`
    UPDATE reality.question SET
      current_answer                   = $1,
      current_answer_bond              = $2,
      current_answer_bond_usd          = $3,
      current_answer_timestamp         = $4,
      history_hash                     = $5,
      last_bond                        = $2,
      cumulative_bonds                 = $6,
      cumulative_bonds_usd             = $7,
      bounty_usd                       = $8,
      answer_count                     = $9,
      scheduled_finalization_timestamp = $10,
      updated_block                    = $11,
      updated_timestamp                = $4
    WHERE id = $12
  `, [currentAnswer, last.bond, currentBondUsd, last.timestamp, last.history_hash,
      cumBonds, cumBondsUsd, bountyUsd, answerCount, schedFinal, last.created_block, questionId]);
}

async function performReorgRollback(db, chainId, conflictBlock) {
  // Gather affected question IDs before any deletes.
  const affected = await db.query(`
    SELECT DISTINCT r.question_id
    FROM reality.response r
    JOIN reality.question q ON r.question_id = q.id
    WHERE q.chain_id = $1 AND r.created_block >= $2
  `, [chainId, conflictBlock]);

  // Un-reveal commitment responses whose reveal landed in the reorged range.
  await db.query(`
    UPDATE reality.response r
    SET answer = null, is_unrevealed = true, revealed_block = null
    FROM reality.question q
    WHERE r.question_id = q.id AND q.chain_id = $1
      AND r.is_commitment = true AND r.revealed_block >= $2
  `, [chainId, conflictBlock]);

  await db.query(`
    DELETE FROM reality.response r
    USING reality.question q
    WHERE r.question_id = q.id AND q.chain_id = $1 AND r.created_block >= $2
  `, [chainId, conflictBlock]);

  await db.query(`
    DELETE FROM reality.claim c
    USING reality.question q
    WHERE c.question_id = q.id AND q.chain_id = $1 AND c.created_block >= $2
  `, [chainId, conflictBlock]);

  await db.query(
    `DELETE FROM reality.question WHERE chain_id = $1 AND created_block >= $2`,
    [chainId, conflictBlock]
  );
  await db.query(
    `DELETE FROM reality.template WHERE chain_id = $1 AND created_block >= $2`,
    [chainId, conflictBlock]
  );
  await db.query(
    `DELETE FROM reality.crowdfund WHERE chain_id = $1 AND created_block >= $2`,
    [chainId, conflictBlock]
  );

  // Remove stored block hashes for the reorged range so re-sync stores canonical ones.
  await db.query(
    `DELETE FROM reality.processed_block WHERE chain_id = $1 AND block_number >= $2`,
    [chainId, conflictBlock]
  );

  for (const row of affected.rows) {
    await recomputeQuestionState(db, row.question_id);
  }

  await db.query(`
    INSERT INTO reality.sync_state (chain_id, last_block) VALUES ($1, $2)
    ON CONFLICT (chain_id) DO UPDATE SET last_block = EXCLUDED.last_block
  `, [chainId, conflictBlock - 1]);
}

// ── ID helpers ─────────────────────────────────────────────────────────────────

const qId       = (addr, qid)          => `${addr.toLowerCase()}-${qid}`;
const tmplKey   = (cid, addr, tid)     => `${cid}-${addr.toLowerCase()}-${tid}`;

// ── Event handlers ─────────────────────────────────────────────────────────────

async function onLogNewTemplate(db, log, args, chainId, blockTs) {
  const addr  = log.address.toLowerCase();
  const block = parseInt(log.blockNumber, 16);
  await db.query(`
    INSERT INTO reality.template
      (id, template_id, contract, chain_id, "user", question_text,
       created_block, created_log_index, created_tx_hash, created_timestamp)
    VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10)
    ON CONFLICT (id) DO NOTHING
  `, [
    tmplKey(chainId, addr, args.template_id),
    args.template_id.toString(), addr, chainId,
    args.user.toLowerCase(),
    args.question_text.replace(/\x00/g, ''),
    block, parseInt(log.logIndex, 16), log.transactionHash, blockTs,
  ]);
}

async function onLogNewQuestion(db, log, args, chainId, blockTs) {
  const addr  = log.address.toLowerCase();
  const block = parseInt(log.blockNumber, 16);
  const id    = qId(addr, args.question_id);

  const tmplRow = await db.query(
    `SELECT question_text FROM reality.template WHERE id = $1`,
    [tmplKey(chainId, addr, args.template_id)]
  );
  const tmplText = tmplRow.rows[0]?.question_text
    ?? BUILTIN_TEMPLATES[args.template_id.toString()]
    ?? null;
  const p = parseQuestion(tmplText, args.question);

  await db.query(`
    INSERT INTO reality.question (
      id, question_id, contract, chain_id, template_id, nonce, data,
      title, type, category, lang, outcomes, question_json,
      creator, arbitrator, opening_timestamp, timeout, content_hash,
      current_answer_bond, min_bond, last_bond, cumulative_bonds, bounty,
      is_pending_arbitration, arbitration_occurred, scheduled_finalization_timestamp,
      created_block, created_log_index, created_tx_hash, created_timestamp,
      updated_block, updated_timestamp
    ) VALUES (
      $1,$2,$3,$4,$5,$6,$7,
      $8,$9,$10,$11,$12,$13,
      $14,$15,$16,$17,$18,
      0,0,0,0,0,
      false,false,0,
      $19,$20,$21,$22,
      $19,$23
    )
    ON CONFLICT (id) DO NOTHING
  `, [
    id, args.question_id, addr, chainId,
    args.template_id.toString(), args.nonce.toString(),
    args.question.replace(/\x00/g, ''),
    p.title, p.type, p.category, p.lang, p.outcomes, p.questionJson ?? null,
    args.user.toLowerCase(), args.arbitrator.toLowerCase(),
    args.opening_ts.toString(), args.timeout.toString(), args.content_hash,
    block, parseInt(log.logIndex, 16), log.transactionHash,
    args.created.toString(),
    blockTs,
  ]);
}

async function onLogNewAnswer(db, log, args, chainId, blockTs) {
  const addr  = log.address.toLowerCase();
  const block = parseInt(log.blockNumber, 16);
  const id    = qId(addr, args.question_id);
  const logIdx = parseInt(log.logIndex, 16);

  // Contradiction check: reality.eth requires strictly increasing bonds (each ≥ 2×
  // previous), so two responses on the same question at the same bond level is
  // impossible without a reorg. If we see one, roll back all data from the
  // conflicting block onwards and let syncChain re-fetch from there.
  const conflict = await db.query(`
    SELECT r.created_block
    FROM reality.response r
    JOIN reality.question q ON r.question_id = q.id
    WHERE r.question_id = $1 AND r.bond = $2 AND r.created_tx_hash != $3
      AND q.chain_id = $4
    LIMIT 1
  `, [id, args.bond.toString(), log.transactionHash, chainId]);

  if (conflict.rows.length > 0) {
    // Use the earlier of the two conflicting blocks so re-sync covers whichever
    // branch placed the event first.
    const conflictBlock = Math.min(Number(conflict.rows[0].created_block), block);
    console.warn(`[reorg] chain ${chainId}: contradiction at block ${conflictBlock} ` +
                 `(question ${id}, bond ${args.bond}) — rolling back`);
    await performReorgRollback(db, chainId, conflictBlock);
    throw new ReorgDetected(conflictBlock, chainId);
  }

  const responseId = args.is_commitment
    ? `${id}-${args.answer}`
    : `${id}-${log.transactionHash}-${logIdx}`;

  const ins = await db.query(`
    INSERT INTO reality.response
      (id, question_id, answer, commitment_hash, bond, "user",
       history_hash, is_commitment, is_unrevealed, timestamp,
       created_block, created_log_index, created_tx_hash)
    VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13)
    ON CONFLICT (id) DO NOTHING
  `, [
    responseId, id,
    args.is_commitment ? null : args.answer,
    args.is_commitment ? args.answer : null,
    args.bond.toString(), args.user.toLowerCase(),
    args.history_hash, args.is_commitment, args.is_commitment,
    args.ts.toString(), block, logIdx, log.transactionHash,
  ]);

  // Only update question state if this response is new (guards against replay).
  if (ins.rowCount > 0) {
    const bond    = args.bond.toString();
    const bondUsd = bondToUsdBigInt(args.bond, addr, chainId).toString();
    const ts      = args.ts.toString();
    if (args.is_commitment) {
      await db.query(`
        UPDATE reality.question SET
          current_answer_bond              = $1,
          current_answer_bond_usd          = $2,
          current_answer_timestamp         = $3,
          history_hash                     = $4,
          last_bond                        = $1,
          cumulative_bonds                 = cumulative_bonds + $1::numeric,
          cumulative_bonds_usd             = cumulative_bonds_usd + $2::numeric,
          answer_count                     = answer_count + 1,
          scheduled_finalization_timestamp = $3::numeric + timeout,
          updated_block = $5, updated_timestamp = $6
        WHERE id = $7
      `, [bond, bondUsd, ts, args.history_hash, block, blockTs, id]);
    } else {
      await db.query(`
        UPDATE reality.question SET
          current_answer                   = $1,
          current_answer_bond              = $2,
          current_answer_bond_usd          = $3,
          current_answer_timestamp         = $4,
          history_hash                     = $5,
          last_bond                        = $2,
          cumulative_bonds                 = cumulative_bonds + $2::numeric,
          cumulative_bonds_usd             = cumulative_bonds_usd + $3::numeric,
          answer_count                     = answer_count + 1,
          scheduled_finalization_timestamp = $4::numeric + timeout,
          updated_block = $6, updated_timestamp = $7
        WHERE id = $8
      `, [args.answer, bond, bondUsd, ts, args.history_hash, block, blockTs, id]);
    }
  }
}

async function onLogAnswerReveal(db, log, args, chainId, blockTs) {
  const addr  = log.address.toLowerCase();
  const block = parseInt(log.blockNumber, 16);
  const id    = qId(addr, args.question_id);

  // Commitment ID = keccak256(abi.encodePacked(question_id, answer_hash, bond))
  const commitmentId = keccak256(encodePacked(
    ['bytes32', 'bytes32', 'uint256'],
    [args.question_id, args.answer_hash, args.bond]
  ));
  await db.query(`
    UPDATE reality.response
    SET answer = $1, is_unrevealed = false, revealed_block = $2, revealed_tx_hash = $3
    WHERE id = $4
  `, [args.answer, block, log.transactionHash, `${id}-${commitmentId}`]);

  await db.query(`
    UPDATE reality.question SET
      current_answer = $1, updated_block = $2, updated_timestamp = $3
    WHERE id = $4
  `, [args.answer, block, blockTs, id]);
}

async function onLogMinimumBond(db, log, args, chainId, blockTs) {
  const id = qId(log.address.toLowerCase(), args.question_id);
  await db.query(
    `UPDATE reality.question SET min_bond = $1 WHERE id = $2`,
    [args.min_bond.toString(), id]
  );
}

async function onLogNotifyOfArbitrationRequest(db, log, args, chainId, blockTs) {
  const block = parseInt(log.blockNumber, 16);
  const id    = qId(log.address.toLowerCase(), args.question_id);
  await db.query(`
    UPDATE reality.question SET
      is_pending_arbitration          = true,
      arbitration_requested_timestamp = $1,
      arbitration_requested_by        = $2,
      updated_block = $3, updated_timestamp = $1
    WHERE id = $4
  `, [blockTs, args.user.toLowerCase(), block, id]);
}

async function onLogCancelArbitration(db, log, args, chainId, blockTs) {
  const block = parseInt(log.blockNumber, 16);
  const id    = qId(log.address.toLowerCase(), args.question_id);
  await db.query(`
    UPDATE reality.question SET
      is_pending_arbitration          = false,
      arbitration_requested_timestamp = null,
      arbitration_requested_by        = null,
      updated_block = $1, updated_timestamp = $2
    WHERE id = $3
  `, [block, blockTs, id]);
}

async function onLogFinalize(db, log, args, chainId, blockTs) {
  const block = parseInt(log.blockNumber, 16);
  const id    = qId(log.address.toLowerCase(), args.question_id);
  await db.query(`
    UPDATE reality.question SET
      current_answer             = $1,
      answer_finalized_timestamp = $2,
      is_pending_arbitration     = false,
      arbitration_occurred       = true,
      updated_block = $3, updated_timestamp = $2
    WHERE id = $4
  `, [args.answer, blockTs, block, id]);
}

async function onLogFundAnswerBounty(db, log, args, chainId, blockTs) {
  const block     = parseInt(log.blockNumber, 16);
  const addr      = log.address.toLowerCase();
  const id        = qId(addr, args.question_id);
  const bountyUsd = bondToUsdBigInt(args.bounty, addr, chainId).toString();
  await db.query(`
    UPDATE reality.question SET
      bounty = $1, bounty_usd = $2, updated_block = $3, updated_timestamp = $4
    WHERE id = $5
  `, [args.bounty.toString(), bountyUsd, block, blockTs, id]);
}

async function onLogClaim(db, log, args, chainId, blockTs) {
  const addr   = log.address.toLowerCase();
  const block  = parseInt(log.blockNumber, 16);
  const logIdx = parseInt(log.logIndex, 16);
  const id     = qId(addr, args.question_id);
  await db.query(`
    INSERT INTO reality.claim (id, question_id, "user", amount, created_block, created_tx_hash, created_timestamp)
    VALUES ($1,$2,$3,$4,$5,$6,$7)
    ON CONFLICT (id) DO NOTHING
  `, [
    `${id}-${log.transactionHash}-${logIdx}`,
    id, args.user.toLowerCase(), args.amount.toString(), block, log.transactionHash, blockTs,
  ]);
}

async function onLogReopenQuestion(db, log, args, chainId, blockTs) {
  const block = parseInt(log.blockNumber, 16);
  const addr  = log.address.toLowerCase();
  const id    = qId(addr, args.question_id);
  await db.query(`
    UPDATE reality.question SET
      reopens_question_id = $1,
      updated_block = $2, updated_timestamp = $3
    WHERE id = $4
  `, [qId(addr, args.reopened_question_id), block, blockTs, id]);
}

async function onCrowdfundCreated(db, log, args, chainId, blockTs) {
  const addr = log.address.toLowerCase();
  await db.query(`
    INSERT INTO reality.crowdfund (id, crowdfund_id, contract, chain_id, question_id, answer, bond, max_previous,
      token, created_block, created_log_index, created_tx_hash, created_timestamp)
    VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13)
    ON CONFLICT (id) DO NOTHING
  `, [
    `${addr}-${args.crowdfundId}`, args.crowdfundId, addr, chainId,
    qId(args.realityETH, args.questionId), args.answer,
    args.bond.toString(), args.maxPrevious.toString(),
    args.token.toLowerCase(),
    parseInt(log.blockNumber, 16), parseInt(log.logIndex, 16), log.transactionHash, blockTs,
  ]);
}

const HANDLERS = {
  LogNewTemplate:                  onLogNewTemplate,
  LogNewQuestion:                  onLogNewQuestion,
  LogNewAnswer:                    onLogNewAnswer,
  LogAnswerReveal:                 onLogAnswerReveal,
  LogMinimumBond:                  onLogMinimumBond,
  LogNotifyOfArbitrationRequest:   onLogNotifyOfArbitrationRequest,
  LogCancelArbitration:            onLogCancelArbitration,
  LogFinalize:                     onLogFinalize,
  LogFundAnswerBounty:             onLogFundAnswerBounty,
  LogClaim:                        onLogClaim,
  LogReopenQuestion:               onLogReopenQuestion,
  CrowdfundCreated:                onCrowdfundCreated,
};

// ── Crowdfund backfill ─────────────────────────────────────────────────────────
// A RealityETH_Crowdfund deployment is usually registered after the main sync has
// already passed its deployment block. The first time a chain's crowdfund contract is
// seen, scan its CrowdfundCreated events up to where the main sync was; the main sync
// covers everything after that.

const CROWDFUND_CREATED_TOPIC = (() => {
  const ev = CROWDFUND_ABI.find(item => item.type === 'event' && item.name === 'CrowdfundCreated');
  return keccak256(enc.encode(`${ev.name}(${ev.inputs.map(i => i.type).join(',')})`));
})();

async function backfillCrowdfund(pool, chain, lastBlock) {
  const cf = chain.crowdfund;
  if (!cf) return;
  const done = await pool.query(
    `SELECT 1 FROM reality.crowdfund_backfill WHERE chain_id = $1 AND contract = $2`,
    [chain.chainId, cf.address]
  );
  if (done.rows.length) return;
  for (let from = cf.startBlock; from <= lastBlock; from += chain.batchSize) {
    const to = Math.min(from + chain.batchSize - 1, lastBlock);
    const logs = await jsonrpc(chain.wideUrls, 'eth_getLogs', [{
      fromBlock: '0x' + from.toString(16),
      toBlock:   '0x' + to.toString(16),
      address:   cf.address,
      topics:    [CROWDFUND_CREATED_TOPIC],
    }]);
    if (!logs.length) continue;
    const blockData = await fetchBlockTimestamps(chain, [...new Set(logs.map(l => parseInt(l.blockNumber, 16)))]);
    for (const log of logs) {
      const { args } = decodeEventLog({ abi: CROWDFUND_ABI, data: log.data, topics: log.topics });
      await onCrowdfundCreated(pool, log, args, chain.chainId, blockData[parseInt(log.blockNumber, 16)].ts);
    }
  }
  await pool.query(`
    INSERT INTO reality.crowdfund_backfill (chain_id, contract, done_block) VALUES ($1, $2, $3)
    ON CONFLICT (chain_id) DO UPDATE SET contract = EXCLUDED.contract, done_block = EXCLUDED.done_block
  `, [chain.chainId, cf.address, lastBlock]);
  console.log(`[${chain.name}] crowdfund backfill done up to block ${lastBlock}`);
}

// ── Sync loop ──────────────────────────────────────────────────────────────────

async function syncChain(pool, chain) {
  const stateRow = await pool.query(
    `SELECT last_block FROM reality.sync_state WHERE chain_id = $1`,
    [chain.chainId]
  );
  const fromBlock = stateRow.rows.length
    ? Number(stateRow.rows[0].last_block) + 1
    : chain.startBlock;
  await backfillCrowdfund(pool, chain, fromBlock - 1);

  const headBlock = await getBlockNumber(chain);
  if (fromBlock > headBlock) return; // nothing new

  const knownBlocks = SPARSE.blocks[chain.name] ?? [];
  let hwm           = SPARSE.hwm[chain.name]    ?? 0;
  // A crowdfund contract the sparse index does not cover yet is fetched with full ranges
  // from its deployment block, so its events are never skipped below the HWM.
  const cf = chain.crowdfund;
  if (cf && SPARSE.meta[chain.name]?.[cf.address] == null) hwm = Math.min(hwm, cf.startBlock - 1);

  let synced = fromBlock;
  let firstBatch = true;
  while (synced <= headBlock) {
    if (chain.batchDelay && !firstBatch)
      await new Promise(r => setTimeout(r, chain.batchDelay));
    firstBatch = false;
    const to = Math.min(synced + chain.batchSize - 1, headBlock);

    let logs;
    let targets = null; // non-null means sparse fetch; null means full-range
    if (to <= hwm) {
      // Below HWM: sparse index is complete — only fetch the exact known event blocks.
      targets = getKnownBlocksInRange(knownBlocks, synced, to);
      if (targets.length === 0) {
        await pool.query(
          `INSERT INTO reality.sync_state (chain_id, last_block) VALUES ($1,$2)
           ON CONFLICT (chain_id) DO UPDATE SET last_block = EXCLUDED.last_block`,
          [chain.chainId, to]
        );
        synced = to + 1;
        continue;
      }
      const parts = [];
      for (let i = 0; i < targets.length; i++) {
        if (chain.sparseDelay && i > 0)
          await new Promise(r => setTimeout(r, chain.sparseDelay));
        parts.push(...await fetchLogs(chain, targets[i], targets[i], chain.narrowUrls));
      }
      logs = parts;
    } else {
      // Above HWM: sparse index not yet complete — fetch full range.
      logs = await fetchLogs(chain, synced, to);
    }

    // Build a label describing what was actually fetched.
    const fetchDesc = targets
      ? `blocks ${targets.join(', ')}`
      : `${synced}–${to}`;

    if (logs.length > 0) {
      // Fetch timestamps+hashes for blocks with events (already fetching these blocks).
      const blockNums = [...new Set(logs.map(l => parseInt(l.blockNumber, 16)))];
      const blockData = await fetchBlockTimestamps(chain, blockNums);

      // Sort by block then log index for correct state application order.
      logs.sort((a, b) => {
        const bn = parseInt(a.blockNumber, 16) - parseInt(b.blockNumber, 16);
        return bn !== 0 ? bn : parseInt(a.logIndex, 16) - parseInt(b.logIndex, 16);
      });

      const client = await pool.connect();
      try {
        await client.query('BEGIN');
        let reorgBlock = null;

        // Pre-check block hashes against previously stored ones. Catches reorgs of
        // template/question events before any handler mutations are applied.
        // Zero extra RPC calls: blockData was already fetched above.
        const hashRows = await client.query(
          `SELECT block_number, block_hash FROM reality.processed_block
           WHERE chain_id = $1 AND block_number = ANY($2::bigint[])`,
          [chain.chainId, blockNums]
        );
        const storedHashes = Object.fromEntries(
          hashRows.rows.map(r => [Number(r.block_number), r.block_hash])
        );
        for (const blockNum of blockNums.slice().sort((a, b) => a - b)) {
          const stored = storedHashes[blockNum];
          if (stored && stored !== blockData[blockNum].hash) {
            console.warn(`[reorg] chain ${chain.chainId}: block ${blockNum} hash changed — rolling back`);
            await performReorgRollback(client, chain.chainId, blockNum);
            reorgBlock = blockNum;
            break;
          }
        }

        if (reorgBlock === null) {
          for (const log of logs) {
            let decoded;
            try {
              const abi = log.address.toLowerCase() === chain.crowdfund?.address ? CROWDFUND_ABI : ABI;
              decoded = decodeEventLog({ abi, data: log.data, topics: log.topics });
            } catch (e) {
              console.warn(`Failed to decode log at ${log.blockNumber}:${log.logIndex}:`, e.message);
              continue;
            }
            const handler = HANDLERS[decoded.eventName];
            if (!handler) continue;
            const blockTs = blockData[parseInt(log.blockNumber, 16)].ts;
            try {
              await handler(client, log, decoded.args, chain.chainId, blockTs);
            } catch (e) {
              if (e instanceof ReorgDetected) { reorgBlock = e.block; break; }
              throw e;
            }
          }
        }

        if (reorgBlock === null) {
          // Store block hashes so future batches can detect hash changes on re-sync.
          // Blocks already beyond CONFIRM_DEPTH are confirmed immediately — no need to
          // re-verify them later (catchup sync, fresh install, indexer was stopped).
          for (const blockNum of blockNums) {
            await client.query(
              `INSERT INTO reality.processed_block (chain_id, block_number, block_hash, confirmed)
               VALUES ($1, $2, $3, $4)
               ON CONFLICT (chain_id, block_number) DO UPDATE SET block_hash = EXCLUDED.block_hash`,
              [chain.chainId, blockNum, blockData[blockNum].hash, blockNum <= headBlock - CONFIRM_DEPTH]
            );
          }
          // Normal path: advance sync state to end of batch.
          await client.query(
            `INSERT INTO reality.sync_state (chain_id, last_block) VALUES ($1,$2)
             ON CONFLICT (chain_id) DO UPDATE SET last_block = EXCLUDED.last_block`,
            [chain.chainId, to]
          );
        }
        // Reorg path: performReorgRollback already reset sync_state; committing
        // here persists the rollback and the block-hash cleanup atomically.
        await client.query('COMMIT');
        if (reorgBlock !== null) {
          console.log(`[${chain.name}] Reorg committed — will re-sync from block ${reorgBlock}`);
          break; // exit the while loop; next syncChain call reads the updated last_block
        }
        console.log(`[${chain.name}] ${fetchDesc}: ${logs.length} events`);
      } catch (e) {
        await client.query('ROLLBACK').catch(() => {});
        throw e;
      } finally {
        client.release();
      }
    } else {
      // No events: update sync state without a full transaction.
      await pool.query(
        `INSERT INTO reality.sync_state (chain_id, last_block) VALUES ($1,$2)
         ON CONFLICT (chain_id) DO UPDATE SET last_block = EXCLUDED.last_block`,
        [chain.chainId, to]
      );
      if (to === headBlock || (to - synced) >= chain.batchSize - 1) {
        console.log(`[${chain.name}] ${fetchDesc}: 0 events`);
      }
    }
    synced = to + 1;
  }
}

async function main() {
  const argv     = process.argv.slice(2);
  const refresh  = argv.includes('--refresh');
  const requested = argv.filter(a => !a.startsWith('--'));

  if (requested.length > 0) {
    // One-shot mode: sync the named chains once and exit.
    const unknown = requested.filter(n => !Object.values(ACTIVE_CHAINS).some(c => c.name === n));
    if (unknown.length) {
      console.error('Unknown chains:', unknown.join(', '));
      console.error('Available:', Object.values(ACTIVE_CHAINS).map(c => c.name).join(', '));
      process.exit(1);
    }
    const chains = Object.values(ACTIVE_CHAINS).filter(c => requested.includes(c.name));
    const pool = new pg.Pool({ connectionString: process.env.DATABASE_URL });
    for (const chain of chains) {
      await bulkConfirmOldBlocks(pool, chain).catch(e =>
        console.error(`[${chain.name}] bulkConfirmOldBlocks error:`, e.message)
      );
      if (refresh) {
        await refreshSparseIndex(chain).catch(e =>
          console.error(`[${chain.name}] sparse refresh error:`, e.message)
        );
      }
      await syncChain(pool, chain).catch(e =>
        console.error(`[${chain.name}] sync error:`, e.message)
      );
      await confirmBlocks(pool, chain).catch(e =>
        console.error(`[${chain.name}] confirmBlocks error:`, e.message)
      );
    }
    await pool.end();
    return;
  }

  writeFileSync(PID_PATH, String(process.pid));
  const cleanup = () => { try { unlinkSync(PID_PATH); } catch {} };
  process.on('exit',   cleanup);
  process.on('SIGTERM', () => process.exit(0));
  process.on('SIGINT',  () => process.exit(0));
  process.on('SIGHUP',  loadConfig);
  // Pre-seed all chains as lazy so loadConfig treats any 'active' entry as a
  // lazy→active transition — queueing a sparse refresh on startup for every
  // active chain regardless of whether the sparse index already has some data.
  for (const chain of Object.values(ACTIVE_CHAINS)) {
    chainModes[chain.chainId] = 'lazy';
  }
  loadConfig();

  const pool = new pg.Pool({ connectionString: process.env.DATABASE_URL });
  console.log('Starting indexer. Poll interval:', POLL_MS, 'ms');
  console.log('Active chains:', Object.values(ACTIVE_CHAINS).map(c => c.name).join(', '));

  // One-time startup pass: bulk-confirm old blocks without RPC. Catches rows that
  // predate the confirmed flag and blocks from a long gap where the indexer was stopped.
  for (const chain of Object.values(ACTIVE_CHAINS)) {
    await bulkConfirmOldBlocks(pool, chain).catch(e =>
      console.error(`[${chain.name}] bulkConfirmOldBlocks error:`, e.message)
    );
  }

  while (true) {
    for (const chain of Object.values(ACTIVE_CHAINS)) {
      const mode = chainModes[chain.chainId] ?? 'lazy';
      if (mode === 'lazy') {
        const last = lastLazySyncAt[chain.chainId] ?? 0;
        if (Date.now() - last < LAZY_INTERVAL_MS) continue;
        // Refresh sparse index before each lazy sync so we only hit blocks with events.
        await refreshSparseIndex(chain).catch(e =>
          console.error(`[${chain.name}] sparse refresh error:`, e.message)
        );
      } else if (pendingRefresh.has(chain.chainId)) {
        // Refresh once on lazy→active transition before catching up.
        pendingRefresh.delete(chain.chainId);
        await refreshSparseIndex(chain).catch(e =>
          console.error(`[${chain.name}] sparse refresh error:`, e.message)
        );
      }
      await syncChain(pool, chain).catch(e =>
        console.error(`[${chain.name}] sync error:`, e.message)
      );
      await confirmBlocks(pool, chain).catch(e =>
        console.error(`[${chain.name}] confirmBlocks error:`, e.message)
      );
      if ((chainModes[chain.chainId] ?? 'lazy') === 'lazy') {
        lastLazySyncAt[chain.chainId] = Date.now();
      }
    }
    await new Promise(r => setTimeout(r, POLL_MS));
  }
}

// Run as a script; skip when imported by tests.
if (process.argv[1] === fileURLToPath(import.meta.url)) {
  main().catch(e => { console.error('Fatal:', e); process.exit(1); });
}

export { onLogNewAnswer, onCrowdfundCreated, recomputeQuestionState, performReorgRollback, ReorgDetected, confirmBlocks, bulkConfirmOldBlocks, ACTIVE_CHAINS };
