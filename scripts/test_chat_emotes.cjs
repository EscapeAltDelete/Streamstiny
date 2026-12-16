// Offline Playwright regression using the app's CSS and actual renderer.
// CHROMIUM=/path/to/chromium node scripts/test_chat_emotes.cjs
const { chromium } = require('playwright');
const fs = require('node:fs/promises');
const assert = require('node:assert/strict');

(async () => {
  const swift = await fs.readFile('Streamstiny/ChatWebView.swift', 'utf8');
  const css = swift.match(/<style>\n([\s\S]*?)<\/style><style id="native-styles">/)[1];
  const browser = await chromium.launch({ executablePath: process.env.CHROMIUM || '/usr/bin/chromium', headless: true });
  try {
    const page = await browser.newPage({ viewport: { width: 390, height: 844 } });
    const origin = 'https://fixtures.invalid', good = origin + '/good.svg', bad = origin + '/bad.svg';
    const errors = [], attempts = [];
    page.on('pageerror', error => errors.push(String(error)));
    await page.route('**/*', route => {
      const url = new URL(route.request().url());
      if (url.pathname === '/chat') return route.fulfill({ contentType: 'text/html',
        body: '<!doctype html><style>' + css + '</style><style id="native-styles"></style><main id="content"></main>' });
      if (url.pathname === '/bad.svg') {
        attempts.push(url);
        if (attempts.length === 1) return route.fulfill({ status: 404, body: '' });
        if (attempts.length === 2) return route.fulfill({ contentType: 'image/svg+xml', body: 'corrupt' });
      }
      return route.fulfill({ contentType: 'image/svg+xml',
        body: '<svg xmlns="http://www.w3.org/2000/svg" width="16" height="16"><rect width="16" height="16" fill="red"/></svg>' });
    });
    await page.goto(origin + '/chat');
    await page.evaluate(() => {
      window.probes = 0;
      window.Image = new Proxy(Image, { construct(target, args) { probes++; return Reflect.construct(target, args); } });
    });
    await page.addScriptTag({ path: 'Streamstiny/ChatRenderer.js' });
    const update = payload => page.evaluate(payload => ChatRenderer.update(payload), payload);
    const row = (id, name, url, count) => ({ id, classes: 'msg-chat', username: 'test', accessibility: name,
      html: ('<div class="emote ' + name + ' not-visible" data-resource="' + url + '">' + name + ' </div>').repeat(count) });
    const records = Array.from({ length: 10 }, (_, i) => row(String(i), 'Repeat', good, 10));
    const stylesheet = '.emote{width:16px;height:16px}.Repeat{background-image:url("' + good + '")}' +
      '@media all{.Retry{background-image:url("' + bad + '"),url("' + good + '")}}';
    await update({ account: { animate: false }, stylesheet, records, ids: records.map(item => item.id) });
    const waitForPixels = async count => {
      await page.waitForFunction(n => document.querySelectorAll('canvas').length >= n, count);
      assert.equal(await page.locator('canvas').count(), count);
      assert(await page.evaluate(() => [...document.querySelectorAll('.emote')].every(node => {
        const pixels = node.querySelector('canvas')?.getContext('2d').getImageData(1, 1, 1, 1).data;
        return pixels && pixels[0] === 255 && pixels[3] === 255;
      })), 'Every visible emote must have one non-blank static frame');
    };
    await waitForPixels(100);
    assert.equal(await page.evaluate(() => probes), 1, '100 copies must share one decode probe');
    await update({ active: false });
    assert.equal(await page.locator('canvas').count(), 0, 'Release suspended static frames');
    await update({ active: true });
    await waitForPixels(100);
    await update({ account: { animate: true } });
    assert.equal(await page.locator('canvas').count(), 0, 'Restore native CSS animation');

    await update({ account: { animate: false }, records: [row('bad', 'Retry', bad, 5)], ids: ['bad'] });
    for (let i = 0; i < 2; i++) {
      await page.waitForFunction(() => document.querySelectorAll('.missing-asset').length === 5);
      await page.evaluate(() => dispatchEvent(new Event('online')));
    }
    await waitForPixels(5);
    assert.deepEqual(attempts.map(url => url.searchParams.getAll('__streamstiny_retry')), [[], ['1'], ['2']]);
    const repaired = await page.evaluate(() => document.querySelector('#native-styles').sheet.cssRules[2].cssRules[0].style.backgroundImage);
    assert.equal(repaired, 'url("' + bad + '?__streamstiny_retry=2"), url("' + good + '")');

    const manifest = Array.from({ length: 100 }, (_, i) => ({ prefix: i ? 'Other' + i : 'Repeat', resource: good, minimumSubTier: i % 2 }));
    await update({ mode: 'picker', manifest, search: 'other1', account: { tier: 0 } });
    assert(await page.locator('[data-name="Other1"]').isDisabled());
    assert.equal(await page.evaluate(() => {
      const observer = new MutationObserver(() => {});
      observer.observe(document.querySelector('#content'), { subtree: true, attributeFilter: ['hidden'] });
      for (let i = 0; i < 20; i++) ChatRenderer.update({ search: i % 2 ? 'OtHER1' : 'other1' });
      return observer.takeRecords().length;
    }), 0, 'Repeated picker filters must not rewrite button visibility');
    await update({ favorites: ['Other1'], account: { tier: 1 } });
    assert(await page.locator('[data-name="Other1"]').isEnabled());
    assert.equal(await page.locator('.emote-item:not([hidden])').count(), 11, 'Reapply the active filter after rebuilding');
    await update({ mode: 'chat', records: [], ids: [] });
    assert.equal(await page.evaluate(() => ChatRenderer.metrics().resources + ChatRenderer.metrics().decoded), 0);
    await page.emulateMedia({ colorScheme: 'dark', reducedMotion: 'no-preference' });
    await update({ account: { animate: true }, hideBadges: true, ids: ['users'], records: [{
      id: 'users', username: 'test', classes: 'msg-chat msg-user', accessibility: 'Names',
      html: '<a class="user">Regular</a> <a class="user subscriber">Subscriber</a> ' +
        '<a class="user flair42">Rainbow</a> <a class="user" style="color:#34c759">Tagged</a>',
    }],
      stylesheet: '.user.subscriber{color:#59aeea}.user.flair42{color:transparent;' +
        'background:linear-gradient(red,blue);background-clip:text;animation:move 3s linear infinite}' +
        '@keyframes move{to{background-position-x:-100%}}',
    });
    const textColors = () => page.locator('.user').evaluateAll(nodes => nodes.map(node => getComputedStyle(node).color));
    const gradient = () => page.locator('.user.flair42').evaluate(node => {
      const css = getComputedStyle(node);
      return [css.animationName, css.backgroundImage.startsWith('linear-gradient(')];
    });
    const dark = await textColors();
    assert.deepEqual(dark, ['rgb(220, 220, 220)', 'rgb(89, 174, 234)', 'rgba(0, 0, 0, 0)', 'rgb(52, 199, 89)']);
    assert.deepEqual(await gradient(), ['move', true]);
    await update({ account: { animate: false } });
    assert.deepEqual(await gradient(), ['none', true], 'Disabling animation keeps the gradient but stops its timeline');
    await update({ account: { animate: true } });
    await page.emulateMedia({ colorScheme: 'light', reducedMotion: 'reduce' });
    await page.waitForFunction(() => document.documentElement.classList.contains('static-emotes'));
    const light = await textColors();
    assert.notEqual(light[0], dark[0], 'Regular light-theme names need native contrast');
    assert.deepEqual(light.slice(1), dark.slice(1), 'Theme and badge visibility must not change flair or local tag colors');
    assert.deepEqual(await gradient(), ['none', true]);
    assert.deepEqual(errors, []);
    console.log('Passed shared static frame, suspension, error recovery, picker filtering, teardown and username style regressions');
  } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });
