(function () {
'use strict';

const PONDER_KEY     = 'reality.ponderUrl';
const RPC_PREFIX     = 'reality.rpcUrl.';
const BROWSER_RPC_KEY = 'reality.useBrowserRpc';
const DEFAULT_PONDER = 'https://indexer.reality.gwei.name/graphql';

// Indexer hostnames we reach by a pinned IP address instead of resolving them via
// DNS. This removes DNS hijacking as a way to redirect or impersonate our indexer:
// the hostname stays what's configured (and the user may still type it), but the
// connection goes to the fixed IP. TLS is unaffected and still fully applies — the
// IP must be in the endpoint certificate's SAN (our indexer's Let's Encrypt cert is
// issued for the bare IP).
const PINNED_IPS = {
  'indexer.reality.gwei.name': '141.94.131.139',
};
const _pinnedLogged = new Set();

// If url's host is a pinned domain, rewrite it to the IP (scheme/port/path/query
// preserved) and announce it once per domain. Non-pinned URLs are returned unchanged.
function applyPinnedIp(url) {
  try {
    const u = new URL(url);
    const ip = PINNED_IPS[u.hostname];
    if (!ip) return url;
    const domain = u.hostname;
    u.hostname = ip;
    if (!_pinnedLogged.has(domain)) {
      console.log(`Using pre-configured IP ${ip} for domain ${domain} instead of using DNS`);
      _pinnedLogged.add(domain);
    }
    return u.toString();
  } catch {
    return url;
  }
}

// Escape for a double-quoted HTML attribute — used for the saved RPC/indexer override URLs,
// which are user-editable and were a target of the localStorage-poisoning XSS.
function esc(s) {
  return String(s == null ? '' : s)
    .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
}

function getChains() {
  const wd = window.RealityWebsiteData;
  if (!wd?.chains) return [];
  return Object.entries(wd.chains)
    .filter(([, c]) => c.realityETHIndexerSupport && !c.deprecated)
    .map(([id, c]) => ({
      id: parseInt(id, 10),
      name: c.display_name || c.chainName,
      defaultRpc: c.hostedRPC || c.rpcUrls?.[0] || '',
    }))
    .sort((a, b) => a.id - b.id);
}

// ── Storage ───────────────────────────────────────────────────────────────────

function getPonderUrl(chainIds) {
  const base = applyPinnedIp(localStorage.getItem(PONDER_KEY) || DEFAULT_PONDER);
  if (!chainIds) return base;
  const ids = (Array.isArray(chainIds) ? chainIds : [chainIds]).filter(Boolean);
  return ids.length ? `${base}?chainIds=${ids.join(',')}` : base;
}
function setPonderUrl(url) {
  const t = (url || '').trim();
  if (t && t !== DEFAULT_PONDER) localStorage.setItem(PONDER_KEY, t);
  else localStorage.removeItem(PONDER_KEY);
}

function getRpcUrl(chainId) {
  return localStorage.getItem(RPC_PREFIX + chainId) || null;
}
function getEffectiveRpcUrl(chainId) {
  const c = window.RealityWebsiteData?.chains?.[chainId];
  return getRpcUrl(chainId)
    || c?.hostedRPC
    || c?.rpcUrls?.find(u => u.startsWith('https://'))
    || null;
}
function setRpcUrl(chainId, url) {
  const t = (url || '').trim();
  if (t) localStorage.setItem(RPC_PREFIX + chainId, t);
  else localStorage.removeItem(RPC_PREFIX + chainId);
}

// ── Chunked eth_getLogs ───────────────────────────────────────────────────────

const CHUNK_KEY_PREFIX = 'reality.rpcChunk.';
function loadChunkSize(rpcUrl) { const v = localStorage.getItem(CHUNK_KEY_PREFIX + rpcUrl); return v ? Number(v) : undefined; }
function saveChunkSize(rpcUrl, size) { try { localStorage.setItem(CHUNK_KEY_PREFIX + rpcUrl, String(size)); } catch { /* quota */ } }

// Parse a suggested block range size from a getLogs error response.
// Handles Alchemy/Infura text "[0xHEX, 0xHEX]" and Infura structured data.from/data.to.
function parseSuggestedRange(err) {
  const d = err?.error?.data;
  if (d?.from != null && d?.to != null) {
    const parse = v => typeof v === 'string' ? parseInt(v, v.startsWith('0x') ? 16 : 10) : Number(v);
    const f = parse(d.from); const t = parse(d.to);
    if (Number.isFinite(f) && Number.isFinite(t) && t > f) return t - f + 1;
  }
  const msg = err?.error?.message || err?.message || '';
  const m = msg.match(/\[0x([0-9a-f]+),\s*0x([0-9a-f]+)\]/i);
  if (m) {
    const f = parseInt(m[1], 16); const t = parseInt(m[2], 16);
    if (Number.isFinite(f) && Number.isFinite(t) && t > f) return t - f + 1;
  }
  return null;
}

// Fetch contract events in chunks, adapting to RPC block-range limits.
// Tries the full range first; if rejected, uses suggested or binary-searched chunk size.
// opts: { rpcUrl, onError(err), stopOnFirst }
async function queryFilter(contract, filter, fromBlock, toBlock, opts = {}) {
  const { rpcUrl, onError, stopOnFirst } = opts;
  let chunkSize = rpcUrl ? loadChunkSize(rpcUrl) : undefined;

  if (!chunkSize) {
    let firstErr;
    try { return await contract.queryFilter(filter, fromBlock, toBlock); }
    catch (err) { firstErr = err; }

    let suggested = parseSuggestedRange(firstErr);
    let probeResult = null;
    let lastErr = firstErr;

    if (!suggested || suggested < 10) {
      let size = Math.floor((toBlock - fromBlock + 1) / 2);
      while (size >= 10) {
        try {
          probeResult = await contract.queryFilter(filter, fromBlock, fromBlock + size - 1);
          suggested = size;
          break;
        } catch (err) {
          const s = parseSuggestedRange(err);
          if (s && s >= 10) { suggested = s; break; }
          lastErr = err;
          size = Math.floor(size / 2);
        }
      }
    }

    if (!suggested || suggested < 10) {
      if (onError) onError(lastErr);
      return [];
    }
    chunkSize = suggested;
    if (rpcUrl) saveChunkSize(rpcUrl, chunkSize);

    const results = probeResult ? [...probeResult] : [];
    const scanFrom = probeResult ? fromBlock + chunkSize : fromBlock;
    if (stopOnFirst && results.length > 0) return results;
    for (let s = scanFrom; s <= toBlock; s += chunkSize) {
      try {
        const chunk = await contract.queryFilter(filter, s, Math.min(s + chunkSize - 1, toBlock));
        results.push(...chunk);
        if (stopOnFirst && results.length > 0) break;
      } catch (err) { if (onError) onError(err); }
    }
    return results;
  }

  const results = [];
  for (let s = fromBlock; s <= toBlock; s += chunkSize) {
    try {
      const chunk = await contract.queryFilter(filter, s, Math.min(s + chunkSize - 1, toBlock));
      results.push(...chunk);
      if (stopOnFirst && results.length > 0) break;
    } catch (err) { if (onError) onError(err); }
  }
  return results;
}

function getUseBrowserRpc() {
  const v = localStorage.getItem(BROWSER_RPC_KEY);
  return v === null || v === 'true';
}
function setUseBrowserRpc(val) {
  if (val) localStorage.removeItem(BROWSER_RPC_KEY);
  else localStorage.setItem(BROWSER_RPC_KEY, 'false');
}

// ── Panel infrastructure ──────────────────────────────────────────────────────

let activePanel = null;
let activeAnchor = null;

function closePanel() {
  if (activePanel) { activePanel.remove(); activePanel = null; activeAnchor = null; }
}

function openPanel(anchorEl, width, buildFn) {
  closePanel();
  const panel = document.createElement('div');
  panel.className = 'sp-panel';
  buildFn(panel);
  document.body.appendChild(panel);
  activePanel = panel;
  activeAnchor = anchorEl;

  const rect = anchorEl.getBoundingClientRect();
  let left = rect.left;
  if (left + width > window.innerWidth - 12) left = window.innerWidth - width - 12;
  panel.style.cssText = `position:fixed;top:${rect.bottom + 6}px;left:${Math.max(8, left)}px;width:${width}px;`;

  const outside = (e) => {
    if (!panel.contains(e.target) && !anchorEl.contains(e.target)) {
      closePanel();
      document.removeEventListener('click', outside, true);
    }
  };
  setTimeout(() => document.addEventListener('click', outside, true), 0);
}

// ── Ponder panel ──────────────────────────────────────────────────────────────

function attachPonderPanel(el) {
  el.classList.add('sp-clickable');
  el.style.cursor = 'pointer';
  el.addEventListener('click', (e) => {
    e.stopPropagation();
    if (activeAnchor === el) { closePanel(); return; }
    openPanel(el, 300, (panel) => {
      const isCustom = localStorage.getItem(PONDER_KEY) !== null;
      const isOffline = el.classList.contains('offline') || el.classList.contains('fail');
      const lastError = el.dataset.lastError || (isOffline ? 'Indexer error' : '');
      const errUrl    = el.dataset.ponderUrl  || '';
      const errHtml   = lastError ? `
        <div class="sp-error-block">
          <div class="sp-error-msg"></div>
          ${errUrl ? '<div class="sp-error-url"></div>' : ''}
        </div>` : '';
      panel.innerHTML = `
        <div class="sp-title">Ponder Indexer</div>
        ${errHtml}
        <label class="sp-label" for="sp-ponder-url">GraphQL endpoint</label>
        <input id="sp-ponder-url" class="sp-input" type="text"
          placeholder="${DEFAULT_PONDER}"
          value="${esc(isCustom ? (localStorage.getItem(PONDER_KEY) || '') : '')}">
        <div class="sp-hint">Leave blank to use the default (<code>${DEFAULT_PONDER}</code>).<br><br><a href="#!/docs/ponder_indexer" onclick="window.RealitySettings&&window.RealitySettings.closePanel()">Run your own →</a></div>
        <div class="sp-actions"><button class="sp-save">Save &amp; reload</button></div>
      `;
      if (lastError) {
        panel.querySelector('.sp-error-msg').textContent = lastError;
        if (errUrl) panel.querySelector('.sp-error-url').textContent = errUrl;
      }
      const inp = panel.querySelector('#sp-ponder-url');
      inp.focus();
      const save = () => { setPonderUrl(inp.value); closePanel(); location.reload(); };
      panel.querySelector('.sp-save').addEventListener('click', save);
      inp.addEventListener('keydown', (e) => {
        if (e.key === 'Enter') save();
        if (e.key === 'Escape') closePanel();
      });
    });
  });
}

// ── RPC panel ─────────────────────────────────────────────────────────────────

function attachRpcPanel(el, currentChainId) {
  el.classList.add('sp-clickable');
  el.style.cursor = 'pointer';
  el.addEventListener('click', (e) => {
    e.stopPropagation();
    if (activeAnchor === el) { closePanel(); return; }
    openPanel(el, 340, (panel) => {
      const chains = getChains();
      const sorted = currentChainId
        ? [chains.find(c => c.id === currentChainId), ...chains.filter(c => c.id !== currentChainId)].filter(Boolean)
        : chains;

      // Show a failure message when the RPC indicator is offline (mirrors the Ponder panel).
      const isOffline = el.classList.contains('offline') || el.classList.contains('fail');
      const lastError = el.dataset.lastError || (isOffline ? 'RPC error' : '');
      const errUrl    = el.dataset.rpcUrl || '';
      const errChain  = el.dataset.rpcChain || '';
      // Prefix the endpoint with its chain — a Gnosis question's arbitration RPC is on
      // mainnet, so a bare URL would be confusing without the chain label.
      const errUrlText = errChain ? `${errChain}: ${errUrl}` : errUrl;
      const errHtml   = lastError ? `
        <div class="sp-error-block">
          <div class="sp-error-msg"></div>
          ${errUrl ? '<div class="sp-error-url"></div>' : ''}
        </div>` : '';

      panel.innerHTML = `
        <div class="sp-title">RPC Endpoints</div>
        ${errHtml}
        <label class="sp-check-row">
          <input type="checkbox" id="sp-use-browser" ${getUseBrowserRpc() ? 'checked' : ''}>
          <span>Use browser wallet (MetaMask) if available</span>
        </label>
        <div class="sp-divider"></div>
        <div class="sp-chain-list" id="sp-chain-list"></div>
        <div class="sp-actions"><button class="sp-save">Save &amp; reload</button></div>
      `;

      if (lastError) {
        panel.querySelector('.sp-error-msg').textContent = lastError;
        if (errUrl) panel.querySelector('.sp-error-url').textContent = errUrlText;
      }

      const listEl = panel.querySelector('#sp-chain-list');
      for (const chain of sorted) {
        const custom = getRpcUrl(chain.id);
        const isCurrent = chain.id === currentChainId;
        const row = document.createElement('div');
        row.className = 'sp-chain-row' + (isCurrent ? ' sp-chain-current' : '');
        row.innerHTML = `
          <div class="sp-chain-name">
            ${chain.name}${isCurrent ? ' <span class="sp-current-tag">current</span>' : ''}
          </div>
          <input class="sp-input" type="text"
            data-chain="${chain.id}"
            placeholder="${chain.defaultRpc}"
            value="${esc(custom || '')}">
        `;
        listEl.appendChild(row);
      }

      const save = () => {
        setUseBrowserRpc(panel.querySelector('#sp-use-browser').checked);
        for (const inp of panel.querySelectorAll('[data-chain]'))
          setRpcUrl(Number(inp.dataset.chain), inp.value);
        closePanel();
        location.reload();
      };
      panel.querySelector('.sp-save').addEventListener('click', save);
    });
  });
}

// ── Styles ────────────────────────────────────────────────────────────────────

function injectStyles() {
  if (document.getElementById('settings-styles')) return;
  const s = document.createElement('style');
  s.id = 'settings-styles';
  s.textContent = `
    .data-ind.sp-clickable { cursor: pointer; }
    .data-ind.sp-clickable:hover:not(.active) {
      color: #fff !important; background: rgba(255,255,255,0.08) !important;
    }
    .sp-panel {
      background: var(--bg-card); border: 1px solid var(--border);
      border-radius: 8px; padding: 14px 16px; z-index: 200;
      box-shadow: 0 8px 24px rgba(0,0,0,0.4);
    }
    .sp-title {
      font-size: 11px; font-weight: 600; text-transform: uppercase;
      letter-spacing: 0.06em; color: var(--text-dim); margin-bottom: 12px;
    }
    .sp-label { display: block; font-size: 12px; color: var(--text-muted); margin-bottom: 6px; }
    .sp-input {
      width: 100%; padding: 6px 9px; box-sizing: border-box;
      background: var(--bg); border: 1px solid var(--border);
      border-radius: 5px; color: var(--text); font-size: 12px;
      font-family: 'SFMono-Regular', Consolas, monospace; outline: none;
    }
    .sp-input:focus { border-color: var(--accent); }
    .sp-hint { font-size: 11px; color: var(--text-dim); margin-top: 5px; line-height: 1.4; }
    .sp-error-block { background: var(--amber-subtle); border: 1px solid var(--amber); border-radius: 5px; padding: 8px 10px; margin-bottom: 12px; }
    .sp-error-msg { font-size: 12px; color: var(--amber); font-weight: 500; }
    .sp-error-url { font-size: 11px; color: var(--text-muted); margin-top: 4px; word-break: break-all; font-family: monospace; }
    .sp-hint code { font-family: monospace; color: var(--text-muted); display: block; overflow-x: auto; white-space: nowrap; margin-top: 3px; }
    .sp-check-row {
      display: flex; align-items: center; gap: 8px; cursor: pointer;
      font-size: 13px; color: var(--text-muted); user-select: none;
    }
    .sp-check-row input { width: 14px; height: 14px; flex-shrink: 0; cursor: pointer; }
    .sp-divider { border-top: 1px solid var(--border-subtle); margin: 12px 0; }
    .sp-chain-list {
      display: flex; flex-direction: column; gap: 10px;
      max-height: 240px; overflow-y: auto;
    }
    .sp-chain-name {
      font-size: 12px; color: var(--text-muted); margin-bottom: 4px;
      display: flex; align-items: center; gap: 6px;
    }
    .sp-chain-current .sp-chain-name { color: var(--text); font-weight: 500; }
    .sp-current-tag {
      font-size: 10px; font-weight: 600; text-transform: uppercase;
      color: var(--accent); letter-spacing: 0.05em;
    }
    .sp-actions { display: flex; justify-content: flex-end; margin-top: 14px; }
    .sp-save {
      padding: 6px 16px; background: var(--accent); border: none;
      border-radius: 5px; color: #fff; font-size: 13px;
      font-weight: 600; cursor: pointer; transition: opacity 0.15s;
    }
    .sp-save:hover { opacity: 0.85; }
    .sp-body { font-size: 13px; color: var(--text-muted); line-height: 1.55; margin: 0; }
  `;
  document.head.appendChild(s);
}

function init() {
  injectStyles();
  const ponderInd = document.getElementById('ind-ponder');
  const rpcInd    = document.getElementById('ind-rpc');
  if (ponderInd) attachPonderPanel(ponderInd);
  if (rpcInd) {
    const m = location.hash.match(/\/network\/(\d+)\//);
    attachRpcPanel(rpcInd, m ? parseInt(m[1], 10) : null);
  }
}
if (document.readyState === 'loading') {
  document.addEventListener('DOMContentLoaded', init);
} else {
  init();
}

window.RealitySettings = {
  getPonderUrl, setPonderUrl,
  getRpcUrl, getEffectiveRpcUrl, setRpcUrl,
  getUseBrowserRpc, setUseBrowserRpc,
  attachPonderPanel, attachRpcPanel,
  openPanel, closePanel,
  getChainIds: () => getChains().map(c => c.id),
  queryFilter,
};

})();
