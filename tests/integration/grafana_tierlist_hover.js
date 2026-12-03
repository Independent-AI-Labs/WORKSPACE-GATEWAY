#!/usr/bin/env node
// grafana_tierlist_hover.js - p51 tier-list popover geometry + rate coloring.
// Hovers every chip and asserts the decomposition popover stays inside every
// clipping ancestor (panel container, scroll viewport) and that the five
// problem-rate rows are colored apart from the context rows.
const { chromium } = require('playwright');

const url = process.env.GRAFANA_URL || 'http://127.0.0.1:3030';
const pw = process.env.GRAFANA_ADMIN_PASSWORD;
if (!pw) {
  console.error('[FAIL] GRAFANA_ADMIN_PASSWORD not set (source repo .env)');
  process.exit(1);
}
const auth = 'Basic ' + Buffer.from('admin:' + pw).toString('base64');

(async () => {
  const browser = await chromium.launch({ headless: true });
  const page = await browser.newPage({ extraHTTPHeaders: { Authorization: auth }, viewport: { width: 1600, height: 1000 } });
  await page.goto(`${url}/grafana/d/gateway-model-experience?from=now-90d&to=now&refresh=`, { waitUntil: 'networkidle', timeout: 60000 });
  await page.waitForSelector('.tl-chip', { timeout: 60000 });
  await page.keyboard.press('Escape');
  await page.waitForTimeout(500);
  await page.keyboard.press('Escape');
  await page.waitForTimeout(1000);

  const n = await page.locator('.tl-chip').count();
  let pass = 0;
  let fail = 0;
  for (let i = 0; i < n; i++) {
    await page.mouse.move(2, 2);
    await page.waitForTimeout(80);
    await page.locator('.tl-chip').nth(i).hover();
    await page.waitForTimeout(120);
    const r = await page.evaluate(idx => {
      const chip = document.querySelectorAll('.tl-chip')[idx];
      const pop = chip.querySelector('.tl-pop');
      const b = pop.getBoundingClientRect();
      let s = { left: 0, top: 0, right: window.innerWidth, bottom: window.innerHeight };
      let a = chip.parentElement;
      while (a && a !== document.documentElement) {
        const cs = getComputedStyle(a);
        if (cs.overflow !== 'visible' || cs.overflowX !== 'visible' || cs.overflowY !== 'visible') {
          const c = a.getBoundingClientRect();
          s = { left: Math.max(s.left, c.left), top: Math.max(s.top, c.top), right: Math.min(s.right, c.right), bottom: Math.min(s.bottom, c.bottom) };
        }
        a = a.parentElement;
      }
      const rate = pop.querySelector('.tl-pop-rate td');
      const ctx = pop.querySelector('tr:not(.tl-pop-rate):not(.tl-pop-price) td');
      const c = chip.getBoundingClientRect();
      const overlaps = b.left < c.right && b.right > c.left && b.top < c.bottom && b.bottom > c.top;
      const gap = Math.min(Math.abs(b.top - c.bottom), Math.abs(c.top - b.bottom));
      return {
        name: chip.querySelector('.tl-name').textContent,
        inside: b.left >= s.left - 0.5 && b.top >= s.top - 0.5 && b.right <= s.right + 0.5 && b.bottom <= s.bottom + 0.5,
        adjacent: !overlaps && gap <= 8,
        shown: getComputedStyle(pop).display === 'block',
        rateColor: rate ? getComputedStyle(rate).color : '',
        ctxColor: ctx ? getComputedStyle(ctx).color : '',
        rates: pop.querySelectorAll('.tl-pop-rate').length
      };
    }, i);
    const ok = r.inside && r.adjacent && r.shown && r.rates === 5 && r.rateColor !== r.ctxColor;
    if (ok) {
      pass++;
      console.log(`[PASS] p51 hover ${r.name}: popover unclipped, adjacent to its chip, 5 colored rate rows`);
    } else {
      fail++;
      console.log(`[FAIL] p51 hover ${r.name}: ${JSON.stringify(r)}`);
    }
  }
  console.log(`Tier-list hover: ${pass} passed, ${fail} failed (${n} chips)`);
  await browser.close();
  process.exit(fail > 0 || n === 0 ? 1 : 0);
})();
