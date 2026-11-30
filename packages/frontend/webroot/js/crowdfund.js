(function () {
'use strict';

// Crowdfunded answers on the question page, backed by the chain's RealityETH_Crowdfund
// contract (RealityWebsiteData.crowdfunds[chainId]). One crowdfund pools one exact bond for
// one answer; the deposit that fills it posts the answer, and it pays reality.eth's return back
// pro rata. question.js owns the page and passes its helpers in through `ctx`.

const CROWDFUND_ABI = [
  'function getCrowdfund(bytes32 id) view returns (tuple(address realityETH, bool posted, address token, bytes32 questionId, bytes32 answer, uint256 bond, uint256 maxPrevious, uint256 totalDeposited, uint256 collected))',
  'function crowdfundId(address realityETH, bytes32 questionId, bytes32 answer, uint256 bond, uint256 maxPrevious) pure returns (bytes32)',
  'function deposits(bytes32 id, address contributor) view returns (uint256)',
  'function claimable(bytes32 id, address contributor) view returns (uint256)',
  'function createCrowdfund(address realityETH, bytes32 questionId, bytes32 answer, uint256 bond, uint256 maxPrevious) returns (bytes32)',
  'function deposit(bytes32 id, uint256 amount) payable',
  'function withdraw(bytes32 id)',
  'function claim(bytes32 id, address contributor)',
  'event CrowdfundCreated(bytes32 indexed crowdfundId, address indexed realityETH, bytes32 indexed questionId, bytes32 answer, uint256 bond, uint256 maxPrevious, address token)',
];

const REFRESH_MS = 30000;

function crowdfundFor(chainId) {
  const cf = window.RealityWebsiteData?.crowdfunds?.[String(chainId)];
  return cf && /^0x[0-9a-fA-F]{40}$/.test(cf.address) ? cf : null;
}

function mount(container, ctx) {
  const cf = crowdfundFor(ctx.chainId);
  if (!container || !cf || !ctx.readProvider) return null;

  const address   = cf.address;
  const readCf    = new ethers.Contract(address, CROWDFUND_ABI, ctx.readProvider);
  const ponderQid = `${ctx.contract.toLowerCase()}-${ctx.questionId}`;
  const el        = ctx.el;

  let data = null, walletAddr = null;
  let ids = [];
  let discovered = false, lastRefresh = 0, refreshing = null;

  container.style.display = '';
  container.replaceChildren(el('div', 'card-title', 'Crowdfunded answers'));
  const intro = el('p', 'cf-intro',
    'Pool the bond for an answer with others. Deposits can be withdrawn until the answer is posted; '
    + 'if it wins, what reality.eth pays back is shared in proportion to deposits.');
  const listEl = el('div', 'cf-list');
  const formEl = el('div', 'cf-open');
  container.append(intro, listEl, formEl);

  function writer() {
    const wp = new ethers.BrowserProvider(window.ethereum);
    return new ethers.Contract(address, CROWDFUND_ABI, new ethers.JsonRpcSigner(wp, walletAddr));
  }

  function questionOpen() {
    return data && !data.isPendingArbitration && !ctx.isFinalized(data.finalizeTS) && !ctx.isBeforeOpening(data.openingTS);
  }

  // ── Discovery: indexer first, then CrowdfundCreated logs (realityETH and questionId are indexed) ──
  async function discoverFromIndexer() {
    const url = window.RealitySettings?.getPonderUrl(ctx.chainId);
    if (!url) return null;
    const query = `{ crowdfunds(where: { questionId: ${JSON.stringify(ponderQid)} }, limit: 100) { items { id } } }`;
    const ctrl = new AbortController();
    const timer = setTimeout(() => ctrl.abort(), 5000);
    try {
      const resp = await fetch(url, {
        method: 'POST', headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ query }), signal: ctrl.signal,
      });
      const json = await resp.json();
      const items = json?.data?.crowdfunds?.items;
      if (!Array.isArray(items)) return null;
      return items.map(i => i.id.split('-').pop()).filter(id => /^0x[0-9a-fA-F]{64}$/.test(id));
    } catch {
      return null;
    } finally {
      clearTimeout(timer);
    }
  }

  async function discoverFromLogs() {
    const filter = readCf.filters.CrowdfundCreated(null, ctx.contract, ctx.questionId);
    const head = await ctx.readProvider.getBlockNumber();
    const logs = await window.RealitySettings.queryFilter(readCf, filter, cf.block || 0, head, { rpcUrl: ctx.rpcUrl });
    return logs.map(l => l.args.crowdfundId);
  }

  async function discover() {
    const found = (await discoverFromIndexer()) ?? (await discoverFromLogs().catch(() => []));
    for (const id of found) if (!ids.includes(id)) ids.push(id);
    discovered = true;
  }

  async function load(id) {
    const c = await readCf.getCrowdfund(id);
    const row = {
      id, posted: c.posted, answer: c.answer, bond: c.bond,
      maxPrevious: c.maxPrevious, total: c.totalDeposited, collected: c.collected,
      mine: 0n, claimable: 0n,
    };
    if (walletAddr) {
      [row.mine, row.claimable] = await Promise.all([readCf.deposits(id, walletAddr), readCf.claimable(id, walletAddr)]);
    }
    return row;
  }

  async function refresh() {
    if (refreshing) return refreshing;
    refreshing = (async () => {
      try {
        if (!discovered) await discover();
        const rows = await Promise.all(ids.map(id => load(id).catch(() => null)));
        lastRefresh = Date.now();
        renderList(rows.filter(r => r && r.bond > 0n));
        renderForm();
      } finally {
        refreshing = null;
      }
    })();
    return refreshing;
  }

  function afterTx() { refresh().catch(() => {}); }

  // ── List ──
  function renderList(rows) {
    if (listEl.contains(document.activeElement)) return;
    rows.sort((a, b) => (a.posted === b.posted ? (b.total > a.total ? 1 : -1) : a.posted ? 1 : -1));
    listEl.replaceChildren(...rows.map(renderRow));
    if (!rows.length) listEl.appendChild(el('p', 'cf-empty', 'No crowdfunds for this question yet.'));
  }

  function renderRow(r) {
    const row = el('div', 'cf-row');
    row.dataset.crowdfundId = r.id;

    const head = el('div', 'cf-head');
    head.appendChild(el('span', `ans-pill ans-${ctx.answerColorClass(r.answer)}`, ctx.answerLabel(r.answer)));
    head.appendChild(el('span', 'cf-bond', ctx.formatBond(r.bond)));
    row.appendChild(head);

    const bar = el('div', 'cf-bar');
    const fill = el('div', 'cf-bar-fill');
    fill.style.width = `${Number((r.total * 100n) / r.bond)}%`;
    bar.appendChild(fill);
    row.appendChild(bar);

    let status;
    if (r.posted) status = 'Answer posted';
    else status = `${ctx.formatBond(r.total)} of ${ctx.formatBond(r.bond)} collected`;
    row.appendChild(el('div', 'cf-status', status));

    if (r.mine > 0n) {
      const parts = [`You put in ${ctx.formatBond(r.mine)}`];
      if (r.claimable > 0n) parts.push(`${ctx.formatBond(r.claimable)} to claim`);
      row.appendChild(el('div', 'cf-meta cf-mine', parts.join(' · ')));
    }

    const actions = el('div', 'cf-actions');
    if (!walletAddr) {
      if (!r.posted && questionOpen()) {
        const btn = el('button', 'btn-connect', 'Connect wallet to join');
        btn.type = 'button';
        btn.addEventListener('click', ctx.connect);
        actions.appendChild(btn);
      }
    } else if (!r.posted) {
      const room = r.bond - r.total;
      if (room > 0n && questionOpen()) actions.appendChild(depositControl(r, room));
      if (r.mine > 0n) {
        actions.appendChild(actionButton('Withdraw my deposit', 'cf-withdraw', btn => ctx.runTx(btn, 'Withdraw my deposit', () => writer().withdraw(r.id), null, afterTx)));
      }
    } else if (r.claimable > 0n) {
      const label = `Claim ${ctx.formatBond(r.claimable)}`;
      actions.appendChild(actionButton(label, 'cf-claim claim-button', btn => ctx.runTx(btn, label, () => writer().claim(r.id, walletAddr), null, afterTx)));
    } else if (r.mine > 0n && ctx.isFinalized(data?.finalizeTS) && r.collected === 0n) {
      actions.appendChild(el('p', 'cf-meta', 'Once the bonds are distributed, your share can be claimed here.'));
    }
    if (actions.childElementCount) row.appendChild(actions);
    return row;
  }

  function actionButton(text, cls, onClick) {
    const btn = el('button', cls, text);
    btn.type = 'button';
    btn.addEventListener('click', () => onClick(btn));
    return btn;
  }

  function depositControl(r, room) {
    const wrap = el('div', 'cf-deposit');
    const input = document.createElement('input');
    input.type = 'number'; input.step = 'any'; input.min = '0';
    input.className = 'bond-input-field cf-amount';
    input.value = ctx.formatEth(room);
    const btn = actionButton('Deposit', 'cf-deposit-button btn-post', () => {
      let amount;
      try { amount = ethers.parseUnits(input.value || '0', ctx.token().decimals); } catch { amount = 0n; }
      if (amount <= 0n) { ctx.showTxError(btn, 'Enter an amount'); return; }
      if (amount > room) amount = room;
      const tokenAddr = ctx.token().address;
      if (tokenAddr) {
        ctx.runTxWithERC20Approval(btn, 'Deposit', walletAddr, tokenAddr, address, amount,
          () => writer().deposit(r.id, amount), null, afterTx);
      } else {
        ctx.runTx(btn, 'Deposit', () => writer().deposit(r.id, 0n, { value: amount }), null, afterTx);
      }
    });
    wrap.append(input, btn);
    return wrap;
  }

  // ── Open a crowdfund ──
  function renderForm() {
    if (formEl.contains(document.activeElement)) return;
    formEl.replaceChildren();
    if (!walletAddr || !questionOpen()) return;

    const qjson = data.qjson || {};
    const type = qjson.type || 'bool';
    const form = el('div', 'cf-open-form');
    form.appendChild(el('div', 'cf-open-title', 'Start a crowdfund'));

    let readAnswer;
    if (type === 'bool' || type === 'single-select') {
      const select = document.createElement('select');
      select.className = 'answer-select cf-open-answer';
      const opts = type === 'bool' ? [['0', 'No'], ['1', 'Yes']] : (qjson.outcomes || []).map((o, i) => [String(i), o]);
      const def = el('option', null, '— Select —'); def.value = ''; def.disabled = true; def.selected = true;
      select.appendChild(def);
      for (const [v, t] of opts) { const o = el('option', null, t); o.value = v; select.appendChild(o); }
      if (!('has_invalid' in qjson && !qjson.has_invalid)) {
        const o = el('option', null, 'Invalid'); o.value = 'invalid'; select.appendChild(o);
      }
      form.appendChild(select);
      readAnswer = () => select.value === 'invalid' ? ctx.invalidValue : select.value;
    } else {
      const input = document.createElement('input');
      input.type = 'text';
      input.className = 'bond-input-field cf-open-answer';
      input.placeholder = type === 'multiple-select' ? 'Selected option numbers, e.g. 0,2'
        : type === 'datetime' ? 'Unix timestamp' : type === 'hash' ? '0x…' : 'Answer';
      form.appendChild(input);
      readAnswer = () => {
        const v = input.value.trim();
        if (v.toLowerCase() === 'invalid') return ctx.invalidValue;
        if (type === 'multiple-select' && v) {
          const chosen = new Set(v.split(',').map(s => parseInt(s.trim(), 10)));
          return Array.from({ length: qjson.outcomes?.length || 0 }, (_, i) => chosen.has(i));
        }
        return v;
      };
    }

    const minBond = [data.bond * 2n, data.minBond || 0n].reduce((a, b) => (b > a ? b : a), 0n);
    const decimals = ctx.token().decimals;
    const bondInput = document.createElement('input');
    bondInput.type = 'number'; bondInput.step = 'any'; bondInput.min = '0';
    bondInput.className = 'bond-input-field cf-open-bond';
    bondInput.value = ctx.formatEth(minBond > 0n ? minBond : 10n ** BigInt(Math.max(0, decimals - 3)));
    const bondRow = el('label', 'cf-field');
    bondRow.append(el('span', 'cf-field-label', `Bond (${ctx.token().symbol})`), bondInput);
    form.appendChild(bondRow);

    const btn = actionButton('Start crowdfund', 'cf-open-button btn-post', async () => {
      const raw = readAnswer();
      if (raw === '' || raw == null) { ctx.showTxError(btn, 'Please choose an answer'); return; }
      let answer, bond;
      try { answer = ctx.answerToBytes32(raw, qjson); } catch { ctx.showTxError(btn, 'That answer cannot be encoded'); return; }
      try { bond = ethers.parseUnits(bondInput.value || '0', ctx.token().decimals); } catch { bond = 0n; }
      if (bond <= 0n || bond < minBond) { ctx.showTxError(btn, `The bond must be at least ${ctx.formatBond(minBond > 0n ? minBond : 1n)}`); return; }
      const maxPrevious = bond / 2n;
      const id = await readCf.crowdfundId(ctx.contract, ctx.questionId, answer, bond, maxPrevious);
      const existing = await readCf.getCrowdfund(id).catch(() => null);
      if (existing && existing.bond > 0n) {
        if (!ids.includes(id)) ids.push(id);
        await refresh();
        listEl.querySelector(`[data-crowdfund-id="${id}"]`)?.scrollIntoView({ block: 'center' });
        return;
      }
      ctx.runTx(btn, 'Start crowdfund',
        () => writer().createCrowdfund(ctx.contract, ctx.questionId, answer, bond, maxPrevious),
        null, () => { if (!ids.includes(id)) ids.push(id); afterTx(); });
    });
    form.appendChild(btn);
    form.appendChild(el('p', 'cf-meta',
      'The deposit that fills the crowdfund posts the answer with this exact bond, if the current bond is at most half of it.'));
    formEl.appendChild(form);
  }

  return {
    update(nextData, nextWallet) {
      data = nextData;
      nextWallet = nextWallet || null;
      const walletChanged = nextWallet !== walletAddr;
      walletAddr = nextWallet;
      if (walletChanged || !lastRefresh || Date.now() - lastRefresh > REFRESH_MS) refresh().catch(() => {});
    },
  };
}

window.RealityCrowdfund = { mount };

})();
