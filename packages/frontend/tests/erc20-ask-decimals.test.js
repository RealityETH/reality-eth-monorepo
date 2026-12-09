import { test, expect } from '@playwright/test';
import { ethers } from 'ethers';
import { snapshot, revert } from './setup/anvil.js';
import { setupPage } from './setup/wallet-mock.js';
import { createErc20AskFixtures } from './setup/fixtures.js';
import { WEBSITE_URL } from './setup/website-server.js';

import { createRequire } from 'module';
const require = createRequire(import.meta.url);
const RC_ERC20_ABI = require('../../contracts/abi/solc-0.8.6/RealityETH_ERC20-3.2.abi.json');

const ASK_URL = `${WEBSITE_URL}/index.html#!/ask`;

// Regression for the ask flow hard-coding 18 decimals (parseEther) for the reward
// and minimum bond. Those amounts are denominated in the contract's ERC20 token, so a
// 6-decimal token like USDC must scale by 6 — otherwise "5" would be sent as 5e18 base
// units (~5 trillion USDC) instead of 5e6. See ask-view.js parseUnits(amount, decimals).

// Intercept the first outgoing sendTransaction and resolve with its params.
function interceptTx(page) {
  return page.evaluate(() =>
    new Promise(resolve => {
      const orig = window.ethereum.request.bind(window.ethereum);
      window.ethereum.request = async (args) => {
        const result = await orig(args);
        if (args.method === 'eth_sendTransaction') resolve(args.params[0]);
        return result;
      };
    })
  );
}

test.describe('ask page: ERC20 token with 6 decimals (USDC-style)', () => {
  let fixtures;
  let snap;

  test.beforeAll(async () => { fixtures = await createErc20AskFixtures(); });
  test.beforeEach(async () => { snap = await snapshot(); });
  test.afterEach(async () => { await revert(snap); snap = await snapshot(); });

  // Make the ask page offer our fork-deployed ERC20 instance as "USDC" on Gnosis (100),
  // with the token configured at 6 decimals. The instance + token are also whitelisted
  // so the wallet mock routes their eth_calls to the fork.
  async function loadAskWithUsdc(page) {
    await setupPage(page, {
      extraContracts: [fixtures.address.toLowerCase(), fixtures.tokenAddress.toLowerCase()],
    });
    await page.route('**/website-data.js*', async route => {
      const resp = await route.fetch();
      const body = await resp.text();
      const inject =
        `;(function(){var d=window.RealityWebsiteData;if(!d)return;` +
        `d.contracts=d.contracts||{};d.contracts['100']=d.contracts['100']||{};` +
        `d.contracts['100']['USDC']={'RealityETH_ERC20-3.2':{address:${JSON.stringify(fixtures.address)},` +
        `token_address:${JSON.stringify(fixtures.tokenAddress)}}};` +
        `d.tokens=d.tokens||{};d.tokens['USDC']=Object.assign({},d.tokens['USDC']||{},{decimals:6});})();`;
      await route.fulfill({ response: resp, body: body + inject });
    });
    await page.goto(ASK_URL);
    await page.waitForSelector('.token-pill[data-token="USDC"]', { timeout: 15000 });
    await page.locator('.token-pill[data-token="USDC"]').click();
    // Only one version injected for USDC, so it auto-selects.
    await expect(page.locator('#ask-version-select')).toHaveValue('RealityETH_ERC20-3.2');
    // Self-arbitration keeps the arbitrator a valid address without external setup.
    await page.locator('#question-arbitrator').selectOption('self');
    await page.locator('#question-body').fill('Does the USDC bond scale by 6 decimals?');
  }

  test('min-bond "2.5" encodes with the token’s 6 decimals (2500000), not 18', async ({ page }) => {
    await loadAskWithUsdc(page);
    await page.locator('#question-minbond').fill('2.5');
    // reward stays 0 → no approve/transferFrom, so the single tx carries min_bond + tokens.

    const txPromise = interceptTx(page);
    await page.locator('#ask-submit-btn').click();
    const tx = await txPromise;

    const iface = new ethers.Interface(RC_ERC20_ABI);
    const decoded = iface.parseTransaction({ data: tx.data, value: tx.value ?? '0x0' });
    expect(decoded.name).toBe('askQuestionWithMinBondERC20');
    expect(decoded.args.min_bond).toBe(2500000n);  // 2.5 * 10^6 — the bug produced 2.5e18
    expect(decoded.args.tokens).toBe(0n);
  });

  test('reward "3" is approved with the token’s 6 decimals (3000000), not 18', async ({ page }) => {
    await loadAskWithUsdc(page);
    await page.locator('#question-reward').fill('3');
    // reward > 0 → the first tx is approve(spender, amount) on the token.

    const txPromise = interceptTx(page);
    await page.locator('#ask-submit-btn').click();
    const tx = await txPromise;

    // First outgoing tx is the ERC20 approval; its amount must use 6 decimals.
    expect(tx.to.toLowerCase()).toBe(fixtures.tokenAddress.toLowerCase());
    const iface = new ethers.Interface(['function approve(address spender, uint256 value)']);
    const decoded = iface.parseTransaction({ data: tx.data });
    expect(decoded.name).toBe('approve');
    expect(decoded.args.value).toBe(3000000n);  // 3 * 10^6 — the bug produced 3e18
  });
});
