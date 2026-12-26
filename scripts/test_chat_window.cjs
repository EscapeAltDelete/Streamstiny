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
        Object.assign(combo, { combo: 2, comboGroup: 'x', classes: 'msg-chat msg-emote' });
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

    const promoted = await page.evaluate(() => {
      const id = 'combo-fixture';
      const html = '<time class="time">19:00</time> <span class="byline"><span class="features">VIP</span> ' +
        '<a class="user">FirstSender</a><span class="ctrl">: </span><span class="tag">[Friend]</span></span>' +
        '<span class="text"><div class="emote combo">Wave</div></span>';
      const row = (combo, comboGroup = 'x2') => ({
        id, html, combo, comboGroup, username: 'firstsender',
        classes: combo > 1 ? 'msg-chat msg-emote' : 'msg-chat msg-user',
        accessibility: combo > 1 ? combo + '-message Wave combo' : 'FirstSender: Wave',
      });
      ChatRenderer.update({ revision: 9, ids: [id], records: [row(1)] });
      const node = document.querySelector('[data-message="' + id + '"]');
      const emote = node.querySelector('.emote'), byline = node.querySelector('.byline');
      const shown = byline.getBoundingClientRect().width > 0 && node.lastElementChild.className === 'text';
      const animation = emote.animate([{ opacity: 1 }, { opacity: 0.5 }], 10000);
      animation.pause(); animation.currentTime = 1250;
      const replacements = ChatRenderer.metrics().replaced;

      ChatRenderer.update({ revision: 10, records: [row(2)] });
      const counter = node.lastElementChild;
      const bylineHidden = getComputedStyle(byline).display === 'none' &&
        [...byline.children].every(child => child.getClientRects().length === 0);
      const two = counter.textContent === '2× combo';
      ChatRenderer.update({ revision: 11, records: [row(5, 'x5')] });
      const nativeMenu = emote.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, cancelable: true }));
      window.comboFixture = { id, row, node, emote, byline };

      return {
        shown, bylineHidden, two,
        five: counter === node.lastElementChild && counter.textContent === '5× combo' &&
          node.dataset.combo === '5' && node.dataset.comboGroup === 'x5',
        keptEmote: node.querySelector('.emote') === emote && emote.textContent === 'Wave' &&
          emote.getAnimations()[0] === animation && animation.currentTime === 1250,
        keptRow: node.isConnected && ChatRenderer.metrics().replaced === replacements,
        menu: nativeMenu && !events.some(event => event.action === 'menu') && node.dataset.username === 'firstsender',
      };
    });
    for (const [key, passed] of Object.entries(promoted)) assert(passed, 'Combo promotion: ' + key);
    const narration = await page.locator('[data-message="combo-fixture"]').ariaSnapshot();
    assert.match(narration, /5-message Wave combo/);
    assert.doesNotMatch(narration, /FirstSender|VIP|Friend/);
    const demoted = await page.evaluate(() => {
      const { id, row, node, emote, byline } = window.comboFixture;
      ChatRenderer.update({ revision: 12, records: [row(1)] });
      return node.isConnected && node.querySelector('.emote') === emote &&
        node.lastElementChild.className === 'text' && !node.hasAttribute('data-combo') &&
        getComputedStyle(byline).display !== 'none' && node.getAttribute('aria-label') === 'FirstSender: Wave';
    });
    assert(demoted, 'Turning a combo back into a single row restores the author without replacing the emote');

    await page.evaluate(() => {
      const { row } = window.comboFixture;
      const tail = Array.from({ length: 100 }, (_, i) => ({
        id: 'later-' + i, html: 'Filler', classes: 'msg-chat msg-user', username: 'test', accessibility: 'test',
      }));
      const records = [row(3), ...tail];
      ChatRenderer.update({ revision: 13, records, ids: records.map(item => item.id) });
      scrollTo(0, document.scrollingElement.scrollHeight);
    });
    await page.waitForFunction(() => !window.comboFixture.emote.isConnected);
    await page.evaluate(() => {
      ChatRenderer.update({ revision: 14, records: [window.comboFixture.row(4)] });
      scrollTo(0, 0);
    });
    await page.waitForFunction(() => {
      const { node, emote } = window.comboFixture;
      return emote.isConnected && node.lastElementChild.textContent === '4× combo';
    });

    const gestures = await page.evaluate(async () => {
      const row = (id, username, text) => ({
        id, username, classes: 'msg-chat msg-user', accessibility: username,
        html: `<a class="user">${username}</a><span class="text">${text}</span>`,
      });
      const rows = [row('a', 'alice', 'Hello'), row('b', 'bob', '<span class="chat-user" data-nick="ALICE">@ALICE</span>'), row('c', 'cai', 'Other')];
      ChatRenderer.update({ records: rows, ids: rows.map(r => r.id) });
      const find = id => document.querySelector(`[data-message="${id}"]`);
      const opacity = id => getComputedStyle(find(id)).opacity;
      const author = find('a').querySelector('.user');
      author.click();
      const nameFocus = opacity('a') === '1' && opacity('b') === '0.3';
      ChatRenderer.update({ records: [row('d', 'alice', 'Again')], ids: ['a', 'b', 'c', 'd'] });
      const liveFocus = opacity('d') === '1' && opacity('c') === '0.3';
      author.click();
      const toggledOff = opacity('b') === '1';
      const mention = find('b').querySelector('.chat-user');
      mention.click();
      const conversation = opacity('a') === '1' && opacity('b') === '1' && opacity('c') === '0.3';
      find('c').querySelector('.text').click();
      const cleared = opacity('c') === '1';
      const down = node => node.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, isPrimary: true, pointerType: 'touch' }));
      down(author);
      author.dispatchEvent(new PointerEvent('pointercancel', { bubbles: true }));
      await new Promise(resolve => setTimeout(resolve, 550));
      const profiles = () => events.filter(event => event.action === 'profile');
      const cancelled = !profiles().length;
      down(mention);
      await new Promise(resolve => setTimeout(resolve, 550));
      mention.dispatchEvent(new PointerEvent('pointerup', { bubbles: true }));
      mention.click();
      const profile = profiles().length === 1 && profiles()[0].id === 'b' && profiles()[0].mention === 'ALICE' && opacity('c') === '1';
      return { nameFocus, liveFocus, toggledOff, conversation, cleared, cancelled, profile };
    });
    for (const [key, passed] of Object.entries(gestures)) assert(passed, 'Chat gesture: ' + key);
    assert.deepEqual(errors, []);
    console.log('Passed chat window, scroll, combo visibility and animation, resync, reorder and reset regressions');
  } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });
