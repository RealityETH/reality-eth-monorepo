import { test, expect } from '@playwright/test';
import { FORK_BLOCK } from './setup/anvil.js';
import { walletMockScript } from './setup/wallet-mock.js';
import { createAnswerTypeFixtures, CONTRACTS } from './setup/fixtures.js';
import { WEBSITE_URL } from './setup/website-server.js';

// Behaviour under test: the #data-status-notice banner that question.js shows above the
// status card. It is exception-only — it must appear for the three actionable data-source
// conditions and STAY SILENT otherwise:
//
//   red  "can't display"  — indexer down AND the question's creation event can't be got
//                           from logs or cache (so there's no question text to show) —
//                           even when plain eth_call reads still work.
//   amber "can't verify"  — indexer served the question but the RPC couldn't be reached
//                           to verify it (the eth_call struct read failed).
//   red  "inconsistent"   — indexer data hard-mismatches the chain (e.g. content hash).
//
// Crucially it must NOT fire when the indexer is healthy and eth_call verification
// succeeds, even if eth_getLogs is failing: the on-chain history/content hashes read via
// eth_call fully verify an up indexer, so missing logs are not a problem on their own.

const BOOL_TEMPLATE = '{"title": "%s", "type": "bool", "category": "%s", "lang": "%s"}';

// A healthy, answerless bool question as the indexer would serve it.
function healthyPonderData(overrides = {}) {
  return {
    question: {
      templateId: '0',
      data: 'Answer-types test: bool',
      title: 'Answer-types test: bool',
      type: 'bool', category: null, lang: null, outcomes: null,
      questionJson: JSON.stringify({ title: 'Answer-types test: bool', type: 'bool' }),
      creator: '0x0000000000000000000000000000000000000000',
      arbitrator: '0x0000000000000000000000000000000000000000',
      openingTimestamp: '0', timeout: '60',
      currentAnswer: null, currentAnswerBond: '0', historyHash: null,
      minBond: '0', bounty: '1000000000000000',
      scheduledFinalizationTimestamp: '0',
      isPendingArbitration: false, arbitrationOccurred: false,
      createdBlock: String(FORK_BLOCK + 1), createdLogIndex: '0',
      createdTxHash: '0x' + '00'.repeat(32), createdTimestamp: '0',
      reopensQuestionId: null,
      ...overrides,
    },
    responses: { items: [] },
    claims: { items: [] },
    reopeners: { items: [] },
  };
}

// Serve the indexer question + the bool template; optionally still answer the
// template(id:) sub-query so the page renders.
function routeIndexer(page, data) {
  return page.route('**/graphql**', (route) => {
    const body = JSON.parse(route.request().postData() || '{}');
    if ((body.query || '').includes('template(id:')) {
      return route.fulfill({ status: 200, contentType: 'application/json',
        body: JSON.stringify({ data: { template: { questionText: BOOL_TEMPLATE } } }) });
    }
    return route.fulfill({ status: 200, contentType: 'application/json',
      body: JSON.stringify({ data }) });
  });
}

test.describe('#data-status-notice banner', () => {
  let fixtures, qUrl;

  test.beforeAll(async () => {
    fixtures = await createAnswerTypeFixtures();
    qUrl = `${WEBSITE_URL}/index.html#!/network/100/question/${CONTRACTS.realityEth30}-${fixtures.boolId}`;
  });

  // ── Red: can't display ──────────────────────────────────────────────────────
  // Indexer down, eth_call WORKS, eth_getLogs FAILS. The struct read succeeds but the
  // LogNewQuestion event (the only source of question text/template) can't be fetched,
  // so we have nothing to display. This is the case that plain eth_call cannot rescue.
  test('indexer down + logs fail (eth_call OK) shows the red "can\'t display" banner', async ({ page }) => {
    await page.addInitScript(walletMockScript({ failLogs: true }));
    await page.route('**/graphql**', (route) =>
      route.fulfill({ status: 200, contentType: 'application/json',
        body: JSON.stringify({ data: { question: null } }) }));

    await page.goto(qUrl);

    const notice = page.locator('#data-status-notice .q-warning.danger');
    await expect(notice).toBeVisible({ timeout: 30000 });
    await expect(notice).toContainText("Couldn't load this question");
    // Answer shown as "Unavailable", not a defaulted "No".
    await expect(page.locator('#answer-banner')).toContainText('Unavailable');
    // Empty status card suppressed.
    await expect(page.locator('#status-card')).toBeHidden();
  });

  // ── Amber: can't verify ─────────────────────────────────────────────────────
  // Indexer healthy, but the RPC eth_call struct read fails so verification can't run.
  // Wallet parked off-chain so chain-100 reads go through the public readProvider, where
  // we fail eth_call at the transport (a node error, not a revert).
  test('indexer healthy + eth_call fails shows the amber "can\'t verify" banner', async ({ page }) => {
    await page.addInitScript(walletMockScript({ chainId: '0x1' }));
    await routeIndexer(page, healthyPonderData());
    await page.route(/127\.0\.0\.1:18545/, async (route) => {
      let body = {};
      try { body = JSON.parse(route.request().postData() || '{}'); } catch {}
      const methods = Array.isArray(body) ? body.map((b) => b.method) : [body.method];
      if (methods.includes('eth_call')) {
        return route.fulfill({ status: 502, contentType: 'text/plain', body: 'bad gateway' });
      }
      return route.continue();
    });

    await page.goto(qUrl);

    const notice = page.locator('#data-status-notice .q-warning.warn');
    await expect(notice).toBeVisible({ timeout: 30000 });
    await expect(notice).toContainText("hasn't been confirmed on-chain");
    // Not the red banner.
    await expect(page.locator('#data-status-notice .q-warning.danger')).toHaveCount(0);
  });

  // ── Red: inconsistent ───────────────────────────────────────────────────────
  // Indexer serves a question whose text doesn't match the chain → content-hash mismatch.
  test('indexer data inconsistent with the chain shows the red "doesn\'t match" banner', async ({ page }) => {
    await page.addInitScript(walletMockScript());
    await routeIndexer(page, healthyPonderData({ data: 'TAMPERED question text' }));

    await page.goto(qUrl);
    await page.waitForSelector('.question-state-open', { timeout: 30000 });

    const notice = page.locator('#data-status-notice .q-warning.danger');
    await expect(notice).toBeVisible({ timeout: 30000 });
    await expect(notice).toContainText("doesn't match the data from the connected RPC node");
  });

  // ── No spurious warning: healthy indexer, failing logs ──────────────────────
  // The key non-regression: eth_call verifies the up indexer fully, so a getLogs failure
  // alone must NOT raise any banner.
  test('indexer healthy + logs fail raises NO banner', async ({ page }) => {
    await page.addInitScript(walletMockScript({ failLogs: true }));
    await routeIndexer(page, healthyPonderData());

    await page.goto(qUrl);
    await page.waitForSelector('.question-state-open', { timeout: 30000 });
    // Wait for background verification to finish (it does, even with logs failing).
    await page.waitForSelector('.data-ind-group.verified', { timeout: 30000 });

    await expect(page.locator('#data-status-notice')).toBeHidden();
  });

  // ── No spurious warning: fully healthy ──────────────────────────────────────
  test('indexer healthy + RPC fully healthy raises NO banner', async ({ page }) => {
    await page.addInitScript(walletMockScript());
    await routeIndexer(page, healthyPonderData());

    await page.goto(qUrl);
    await page.waitForSelector('.question-state-open', { timeout: 30000 });
    await page.waitForSelector('.data-ind-group.verified', { timeout: 30000 });

    await expect(page.locator('#data-status-notice')).toBeHidden();
  });
});
