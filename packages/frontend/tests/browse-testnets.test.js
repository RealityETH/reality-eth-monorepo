import { test, expect } from '@playwright/test';
import { WEBSITE_URL } from './setup/website-server.js';

const SEPOLIA = 11155111;

async function loadBrowsePage(page, hash = '#/browse') {
  const listQueries = [];
  await page.route('**/graphql**', route => {
    const query = route.request().postDataJSON()?.query || '';
    if (query.includes('questions(limit: 50')) listQueries.push(query);
    return route.fulfill({
      status: 200,
      contentType: 'application/json',
      body: JSON.stringify({ data: { questions: { items: [], pageInfo: { hasNextPage: false, endCursor: null } } } }),
    });
  });
  await page.goto(`${WEBSITE_URL}/index.html${hash}`);
  await page.waitForSelector('#chain-filter-bar .filter-btn-testnets');
  await expect.poll(() => listQueries.length).toBeGreaterThan(0);
  return listQueries;
}

const sepoliaChip = page => page.locator(`#chain-filter-bar .filter-btn[data-chain="${SEPOLIA}"]`);
const testnetsBtn = page => page.locator('#chain-filter-bar .filter-btn-testnets');

test.describe('testnets in the question list', () => {
  test('are left out by default', async ({ page }) => {
    const queries = await loadBrowsePage(page);
    expect(queries.at(-1)).toMatch(new RegExp(`chainId_not_in: \\[[^\\]]*\\b${SEPOLIA}\\b`));
    await expect(sepoliaChip(page)).toBeHidden();
    await expect(testnetsBtn(page)).not.toHaveClass(/active/);
  });

  test('are shown after turning on Testnets, which is remembered', async ({ page }) => {
    const queries = await loadBrowsePage(page);
    const before = queries.length;
    await testnetsBtn(page).click();
    await expect.poll(() => queries.length).toBeGreaterThan(before);
    expect(queries.at(-1)).not.toContain('chainId_not_in');
    await expect(sepoliaChip(page)).toBeVisible();
    await expect(testnetsBtn(page)).toHaveClass(/active/);

    await page.reload();
    await page.waitForSelector('#chain-filter-bar .filter-btn-testnets.active');
    await expect(sepoliaChip(page)).toBeVisible();
  });

  test('turning Testnets off drops a selected testnet', async ({ page }) => {
    const queries = await loadBrowsePage(page);
    await testnetsBtn(page).click();
    await sepoliaChip(page).click();
    await expect.poll(() => queries.at(-1)).toContain(`chainId: ${SEPOLIA}`);
    await testnetsBtn(page).click();
    await expect.poll(() => queries.at(-1)).toContain('chainId_not_in');
    await expect(sepoliaChip(page)).toBeHidden();
  });

  test('a testnet named in the link is still shown', async ({ page }) => {
    const queries = await loadBrowsePage(page, `#/browse/network/${SEPOLIA}`);
    expect(queries.at(-1)).toContain(`chainId: ${SEPOLIA}`);
    await expect(sepoliaChip(page)).toBeVisible();
    await expect(sepoliaChip(page)).toHaveClass(/active/);
  });
});
