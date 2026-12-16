// Offline Playwright regression for the app's actual renderer and chat CSS.
// CHROMIUM=/path/to/chromium node scripts/test_chat_window.cjs
const { chromium } = require('playwright');
const fs = require('node:fs/promises');
const assert = require('node:assert/strict');

(async () => {
  const swift = await fs.readFile('Streamstiny/ChatWebView.swift', 'utf8');
  const css = swift.match(/<style>\n([\s\S]*?)<\/style><style id="native-styles">/)[1];
  const browser = await chromium.launch({ executablePath: process.env.CHROMIUM || '/usr/bin/chromium', headless: true });
  try {
    const page = await browser.newPage({ viewport: { width: 390, height: 844 } });
    const errors = [];
    page.on('pageerror', error => errors.push(String(error)));
    await page.setContent('<!doctype html><style>' + css + '</style><style id="native-styles"></style><main id="content"></main>');
    await page.evaluate(() => {
      window.events = [];
      window.webkit = { messageHandlers: { chat: { postMessage: item => events.push(item) } } };
    });
    await page.addScriptTag({ path: 'Streamstiny/ChatRenderer.js' });
    for (const count of [1000, 5000]) {
      const result = await page.evaluate(count => {
        const content = document.getElementById('content');
        const make = i => ({ id: 'm-' + i, html: 'Message ' + i, classes: 'msg-chat', username: 'test', accessibility: 'test' });
        const ids = rows => rows.map(row => row.id);
        const old = Array.from({ length: count }, (_, i) => make(i));
        const combo = old.at(-1);
        Object.assign(combo, { combo: 2, comboGroup: 'x', html: 'Test <span class="combo"></span>' });
        const incoming = Array.from({ length: 10 }, (_, i) => make(count + i));
        const next = ids(old.slice(10).concat(incoming));
        const delta = { count, tail: combo.id, remove: ids(old.slice(0, 10)), append: ids(incoming) };
        function run(order) {
          ChatRenderer.update({ revision: 1, records: old, ids: ids(old) });
          const tail = content.lastElementChild;
          const counter = tail.querySelector('.combo');
          const before = ChatRenderer.metrics();
          // Count order work inside this update only, not wall time or layout.
          const has = Set.prototype.has;
          const sibling = Object.getOwnPropertyDescriptor(Element.prototype, 'nextElementSibling');
          let lookups = 0, siblings = 0;
          try {
            Set.prototype.has = function (id) {
              if (typeof id === 'string' && id.startsWith('m-')) lookups++;
              return has.call(this, id);
            };
            Object.defineProperty(Element.prototype, 'nextElementSibling', { ...sibling, get() {
              siblings++;
              return sibling.get.call(this);
            } });
            ChatRenderer.update({ revision: 2, ...order, records: [{ ...combo, combo: 3 }, ...incoming] });
          } finally {
            Set.prototype.has = has;
            Object.defineProperty(Element.prototype, 'nextElementSibling', sibling);
          }
          const after = ChatRenderer.metrics();
          const actual = [...content.children].map(node => node.dataset.message);
          return {
            lookups, siblings, orderBytes: JSON.stringify(order).length,
            correct: actual.length === next.length && actual.every((id, i) => id === next[i]),
            combo: counter.isConnected && counter.textContent === '3× combo',
            inserted: after.inserted - before.inserted, removed: after.removed - before.removed,
            pinned: Math.abs(document.scrollingElement.scrollHeight - innerHeight - scrollY) < 1,
          };
        }
        return { snapshot: run({ ids: next }), slide: run({ delta }) };
      }, count);
      for (const sample of Object.values(result)) {
        assert(sample.correct && sample.combo && sample.pinned, 'Keep order, combo node and bottom pin');
        assert.equal(sample.inserted, 10);
        assert.equal(sample.removed, 10);
      }
      assert(result.slide.orderBytes < result.snapshot.orderBytes / 10);
      assert(result.slide.lookups <= 20 && result.slide.siblings <= 20, 'Order work must not scan retained rows');
      console.log(count, result);
    }

    const read = await page.evaluate(() => {
      const content = document.getElementById('content');
      dispatchEvent(new PointerEvent('pointerdown'));
      scrollTo(0, 1800);
      dispatchEvent(new Event('scroll'));
      const anchor = document.elementFromPoint(12, 2).closest('[data-message]');
      const y = anchor.getBoundingClientRect().top;
      const writes = ChatRenderer.metrics().scrollWrites;
      const arrival = { id: 'new', html: 'incoming', classes: 'msg-chat', username: 'test', accessibility: 'incoming' };
      ChatRenderer.update({ revision: 3, interacting: true, records: [arrival], delta: {
        count: 5000, tail: 'm-5009', remove: ['m-10', 'm-11', 'm-12'], append: [arrival.id],
      } });
      const stable = Math.abs(anchor.getBoundingClientRect().top - y) < 1 && writes === ChatRenderer.metrics().scrollWrites;
      const padded = !!content.style.paddingTop;
      dispatchEvent(new PointerEvent('pointerup'));
      return { stable, padded, id: anchor.dataset.message, y, writes };
    });
    assert(read.stable && read.padded, 'Pruning must not interrupt touch scrolling');
    await page.waitForFunction(() => !document.getElementById('content').style.paddingTop);
    const recovery = await page.evaluate(read => {
      const content = document.getElementById('content');
      const anchor = document.querySelector('[data-message="' + read.id + '"]');
      const writes = ChatRenderer.metrics().scrollWrites;
      const id = 'append';
      ChatRenderer.update({ revision: 4, records: [{ id, html: id, classes: 'msg-chat', username: 'test', accessibility: id }],
        delta: { count: 4998, tail: 'new', remove: [], append: [id] } });
      const stable = Math.abs(anchor.getBoundingClientRect().top - read.y) < 1 && writes === ChatRenderer.metrics().scrollWrites;
      const delta = { count: 4999, tail: id, remove: ['new'], append: [] };
      ChatRenderer.update({ revision: 6, records: [], delta }); // same count and tail, missed update
      ChatRenderer.update({ revision: 5, records: [], delta: { ...delta, tail: 'stale' } });
      ChatRenderer.update({ revision: 5, records: [], delta: { ...delta, append: ['missing'] } });
      const untouched = content.childElementCount === 4999 && content.lastElementChild.dataset.message === id;
      const ids = ['new', 'm-15', id];
      ChatRenderer.update({ revision: 7, ids, records: ids.map(id => ({
        id, html: id, classes: 'msg-chat', username: 'test', accessibility: id,
      })) });
      const reordered = [...content.children].map(node => node.dataset.message);
      ChatRenderer.update({ revision: 8, ids: [], records: [] });
      return { writes, stable, untouched, reordered, empty: ChatRenderer.metrics().nodes === 0,
        resync: events.filter(event => event.action === 'resync').length };
    }, read);
    assert.equal(recovery.writes, read.writes + 1, 'Apply one correction after scrolling');
    assert(recovery.stable, 'An append below a reader must not move their anchor');
    assert(recovery.untouched && recovery.resync === 3, 'Reject stale deltas before mutating rows');
    assert.deepEqual(recovery.reordered, ['new', 'm-15', 'append']);
    assert(recovery.empty);
    assert.deepEqual(errors, []);
    console.log('Passed chat window, scroll, combo, resync, reorder and reset regressions');
  } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });
