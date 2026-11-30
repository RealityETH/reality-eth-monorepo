import { test, expect } from '@playwright/test';
import { ethers } from 'ethers';
import { readFileSync } from 'fs';
import { createRequire } from 'module';
import { snapshot, revert, increaseTime, ANVIL_URL, TEST_ACCOUNT } from './setup/anvil.js';
import { setupPage } from './setup/wallet-mock.js';
import { createFixtures, CONTRACTS } from './setup/fixtures.js';
import { WEBSITE_URL } from './setup/website-server.js';

const require = createRequire(import.meta.url);
const CROWDFUND_ABI = require('../../contracts/abi/solc-0.8.20/RealityETH_Crowdfund.abi.json');
const CROWDFUND_BIN = readFileSync(new URL('../../contracts/bytecode/RealityETH_Crowdfund.bin', import.meta.url), 'utf8').trim();

// Second default anvil account, funded on the fork.
const OTHER = new ethers.Wallet('0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d');
const YES = '0x0000000000000000000000000000000000000000000000000000000000000001';
const BOND = ethers.parseEther('0.002');

test.describe('crowdfunded answers', () => {
  let fixtures, provider, crowdfund, crowdfundAddr, snap;

  test.beforeAll(async () => {
    fixtures = await createFixtures();
    provider = new ethers.JsonRpcProvider(ANVIL_URL, undefined, { cacheTimeout: -1 });
    const deployer = new ethers.NonceManager(new ethers.Wallet(TEST_ACCOUNT.privateKey, provider));
    const deployed = await new ethers.ContractFactory(CROWDFUND_ABI, CROWDFUND_BIN, deployer).deploy();
    await deployed.waitForDeployment();
    crowdfundAddr = (await deployed.getAddress()).toLowerCase();
    crowdfund = new ethers.Contract(crowdfundAddr, CROWDFUND_ABI, provider);
  });

  test.beforeEach(async () => { snap = await snapshot(); });
  test.afterEach(async () => { await revert(snap); });

  // Registers the test deployment as the chain's crowdfund contract, as generate_website_data.js would.
  // indexed: crowdfund ids the mocked indexer lists for the question.
  async function loadQuestion(page, { register = true, indexed = null } = {}) {
    await setupPage(page, { extraContracts: [crowdfundAddr] });
    if (indexed) {
      await page.route('**/graphql**', async route => {
        const query = route.request().postDataJSON()?.query || '';
        const data = query.includes('crowdfunds(')
          ? { crowdfunds: { items: indexed.map(id => ({ id: `${crowdfundAddr}-${id}` })) } }
          : { question: null };
        await route.fulfill({ status: 200, contentType: 'application/json', body: JSON.stringify({ data }) });
      });
    }
    if (register) {
      await page.route('**/js/vendor/website-data.js*', async route => {
        const resp = await route.fetch();
        const body = await resp.text()
          + `window.RealityWebsiteData.crowdfunds = { "100": { "address": "${crowdfundAddr}", "block": 0 } };\n`;
        await route.fulfill({ response: resp, body });
      });
    }
    await page.goto(`${WEBSITE_URL}/index.html#!/network/100/question/${CONTRACTS.realityEth30}-${fixtures.boolQuestionId}`);
    await page.waitForSelector('input[name="questionBond"]', { timeout: 30000 });
  }

  function idFor() {
    return crowdfund.crowdfundId(CONTRACTS.realityEth30, fixtures.boolQuestionId, YES, BOND, BOND / 2n);
  }

  async function waitFor(fn, timeout = 30000) {
    const deadline = Date.now() + timeout;
    for (;;) {
      if (await fn().catch(() => false)) return;
      if (Date.now() > deadline) throw new Error('condition not met');
      await new Promise(r => setTimeout(r, 300));
    }
  }

  async function createAndDeposit(signer, amount) {
    const c = crowdfund.connect(signer.connect(provider));
    const id = await idFor();
    if ((await crowdfund.getCrowdfund(id)).bond === 0n) {
      await (await c.createCrowdfund(CONTRACTS.realityEth30, fixtures.boolQuestionId, YES, BOND, BOND / 2n)).wait();
    }
    if (amount) await (await c.deposit(id, 0, { value: amount })).wait();
    return id;
  }

  test('card stays hidden on a chain without a crowdfund contract', async ({ page }) => {
    await loadQuestion(page, { register: false });
    await expect(page.locator('#crowdfund-section')).toBeHidden();
  });

  test('open, fill and claim a crowdfund from the question page; the filling deposit posts', async ({ page }) => {
    await loadQuestion(page);
    const card = page.locator('#crowdfund-section');
    await expect(card).toBeVisible();
    await expect(card.locator('.cf-empty')).toBeVisible({ timeout: 30000 });

    await card.locator('select.cf-open-answer').selectOption('1');
    await card.locator('input.cf-open-bond').fill('0.002');
    await card.locator('button.cf-open-button').click();
    const id = await idFor();
    await waitFor(async () => (await crowdfund.getCrowdfund(id)).bond === BOND);

    const row = card.locator(`.cf-row[data-crowdfund-id="${id}"]`);
    await expect(row).toBeVisible({ timeout: 30000 });
    await row.locator('input.cf-amount').fill('0.0015');
    await row.locator('button.cf-deposit-button').click();
    await waitFor(async () => (await crowdfund.deposits(id, TEST_ACCOUNT.address)) === ethers.parseEther('0.0015'));

    await createAndDeposit(OTHER, ethers.parseEther('0.0005'));
    const reality = new ethers.Contract(CONTRACTS.realityEth30, ['function getBestAnswer(bytes32) view returns (bytes32)'], provider);
    expect(await reality.getBestAnswer(fixtures.boolQuestionId)).toBe(YES);
    await page.reload();
    await expect(row.locator('.cf-status')).toHaveText('Answer posted', { timeout: 30000 });

    await increaseTime(fixtures.timeout + 1);
    await page.reload();
    await page.waitForSelector('.claim-section button.claim-button', { state: 'visible', timeout: 30000 });
    await page.locator('.claim-section button.claim-button').click();
    const holder = await crowdfund.holderOf(id);
    const realityBalance = new ethers.Contract(CONTRACTS.realityEth30, ['function balanceOf(address) view returns (uint256)'], provider);
    await waitFor(async () => (await realityBalance.balanceOf(holder)) > 0n);

    await page.reload();
    const payout = BOND + ethers.parseEther('0.001');
    const share = payout * 3n / 4n;
    const claimBtn = row.locator('button.cf-claim');
    await expect(claimBtn).toHaveText(`Claim ${ethers.formatEther(share)} XDAI`, { timeout: 30000 });
    const before = await provider.getBalance(OTHER.address);
    await claimBtn.click();
    await waitFor(async () => (await crowdfund.claimable(id, TEST_ACCOUNT.address)) === 0n);
    expect(await provider.getBalance(OTHER.address)).toBe(before);
    expect(await crowdfund.claimable(id, OTHER.address)).toBe(payout / 4n);
  });

  test('crowdfunds listed by the indexer are shown without a log scan', async ({ page }) => {
    const id = await createAndDeposit(OTHER, ethers.parseEther('0.0005'));
    const crowdfundLogScans = [];
    page.on('request', req => {
      const body = req.postData() || '';
      if (body.includes('eth_getLogs') && body.toLowerCase().includes(crowdfundAddr.slice(2))) crowdfundLogScans.push(body);
    });
    await loadQuestion(page, { indexed: [id] });
    const row = page.locator(`#crowdfund-section .cf-row[data-crowdfund-id="${id}"]`);
    await expect(row.locator('.cf-status')).toHaveText('0.0005 XDAI of 0.002 XDAI collected', { timeout: 30000 });
    expect(crowdfundLogScans).toEqual([]);
  });

  test('a contributor withdraws before the answer is posted', async ({ page }) => {
    const id = await createAndDeposit(OTHER, ethers.parseEther('0.0005'));
    await loadQuestion(page);
    const row = page.locator(`#crowdfund-section .cf-row[data-crowdfund-id="${id}"]`);
    await expect(row.locator('.cf-status')).toHaveText('0.0005 XDAI of 0.002 XDAI collected', { timeout: 30000 });

    await row.locator('input.cf-amount').fill('0.001');
    await row.locator('button.cf-deposit-button').click();
    await waitFor(async () => (await crowdfund.deposits(id, TEST_ACCOUNT.address)) === ethers.parseEther('0.001'));

    await expect(row.locator('button.cf-withdraw')).toBeVisible({ timeout: 30000 });
    await row.locator('button.cf-withdraw').click();
    await waitFor(async () => (await crowdfund.deposits(id, TEST_ACCOUNT.address)) === 0n);
    expect((await crowdfund.getCrowdfund(id)).totalDeposited).toBe(ethers.parseEther('0.0005'));
  });
});
