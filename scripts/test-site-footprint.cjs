// Run like test-mobile-browser.cjs. Only the static homepage is needed.
const assert = require('node:assert/strict');
const path = require('node:path');
const {pathToFileURL} = require('node:url');
const {chromium} = require(process.env.MARLIN_PLAYWRIGHT_MODULE || 'playwright-core');

async function main() {
  const browser = await chromium.launch({executablePath: process.env.MARLIN_CHROMIUM_PATH || undefined});
  try {
    const page = await browser.newPage({offline: true});
    await page.goto(pathToFileURL(path.resolve(__dirname, '../site/index.html')).href);
    const section = page.locator('#footprint');
    await page.evaluate(() => document.fonts.ready);
    for (const width of [320, 375, 390, 430, 431, 560, 561, 732, 1024, 1440]) {
      await page.setViewportSize({width, height: 900});
      const result = await section.evaluate(root => ({
        visible: [...root.querySelectorAll('table')].filter(t => t.offsetWidth).length,
        overflow: [...root.querySelectorAll('*')].filter(el =>
          el.clientWidth && el.scrollWidth > el.clientWidth
        ).map(el => el.className || el.tagName),
      }));
      assert.equal(result.visible, 3, 'All benchmark tables should be visible on load');
      assert.deepEqual(result.overflow, [], 'Horizontal overflow at ' + width + 'px');
    }
  } finally {
    await browser.close();
  }
}

main().catch(error => { console.error(error); process.exitCode = 1; });
