'use strict';

// Scenarios of tests/lynz_test.zig: pages of tests/lynz/app as the app lynz builds from them renders them (pages.json),
// the browser runtime (lyn.js, nav.js) and the answers of the app's server functions (rpc.json), in a fake browser.
// node lynz_scenarios.js runs each scenario in a process of its own.

const assert = require('assert');
const path = require('path');
const fs = require('fs');
const file = (name) => path.join(__dirname, name);
console.error = () => {};

/** The page at url in a fake browser; with loading, its scripts run while the document is still loading, as a real
 * browser runs those at the end of the <body>: the islands hydrate together, on DOMContentLoaded. */
function open(url, loading) {
  const pages = JSON.parse(fs.readFileSync(file('pages.json'), 'utf8'));
  const answers = JSON.parse(fs.readFileSync(file('rpc.json'), 'utf8'));
  const { installBrowser, settle } = require('./fake-browser.js');
  const b = installBrowser(pages, url);
  // As a browser: an element that leaves the document (a row moved, or a whole page swapped) loses the focus
  const { FakeNode } = require('./fake-dom.js');
  const removeChild = FakeNode.prototype.removeChild;
  FakeNode.prototype.removeChild = function (node) {
    const active = global.document && global.document.activeElement;
    if (active && typeof node.contains === 'function' && node.contains(active)) global.document.activeElement = global.document.body;
    return removeChild.call(this, node);
  };
  const pageFetch = global.fetch;
  const calls = [];
  global.fetch = async (u, opts) => {
    if (String(u).endsWith('/_lyn/rpc')) {
      const req = JSON.parse(opts.body);
      calls.push(req);
      const key = req.fn + ' ' + JSON.stringify(req.args);
      if (!(key in answers)) throw new Error('lynz_scenarios: no answer recorded for ' + key);
      const body = answers[key];
      return { ok: true, status: 200, headers: { get: () => 'application/json' }, text: async () => body, json: async () => JSON.parse(body) };
    }
    return pageFetch(u, opts);
  };
  if (loading) b.document.readyState = 'loading';
  b.start(file('lyn.js'));
  if (loading) {
    b.document.readyState = 'interactive';
    b.document.dispatchEvent({ type: 'DOMContentLoaded' });
  }
  const text = (sel) => b.$(sel).textContent;
  const type = async (sel, value) => {
    const el = b.$(sel);
    el.value = value;
    el.dispatchEvent({ type: 'input' });
    await settle(20);
  };
  const click = async (sel) => {
    b.$(sel).click();
    await settle(20);
  };
  return { ...b, pages, calls, text, type, click, settle };
}

/** The errors reported, as "component: where: message" (the error's name for code that doesn't parse). */
const failures = (p) => p.errors.map((e) => e.component + ': ' + e.where + ': ' + (e.error instanceof SyntaxError ? 'SyntaxError' : e.error && e.error.message));

/** Whether the island of comp counts a click. */
async function works(p, comp) {
  const el = p.$('[data-pe-comp="' + comp + '"]');
  el.querySelector('button').click();
  await p.settle(20);
  return el.querySelector('button').textContent === '1';
}

/** The islands of /first-render: Broken's code throws on its first render, First and Third work. */
async function brokenOnFirstRender(p) {
  assert.ok(await works(p, 'First'), 'the island before it works');
  assert.ok(await works(p, 'Third'), 'the island after it works');
  assert.ok(!(await works(p, 'Broken')), 'the broken one stays as the server rendered it');
  // (an error no lyn.guard() or hydration took would be here as { script }: thrown out of the page's script)
  assert.deepStrictEqual(failures(p), ['Broken: hydrating: broken on first render'], 'reported once, with its component');
}

const scenarios = {
  /** docs/getting-started.md Step 5, as written: typing shows a preview, Save calls saveNote on the server (DC-01) */
  async quicknotes() {
    const p = open('/');
    assert.strictEqual(p.text('strong'), '');
    await p.type('input', 'hello');
    assert.strictEqual(p.text('strong'), 'hello', 'the draft preview follows the input');
    await p.click('button');
    assert.deepStrictEqual(p.calls, [{ fn: 'saveNote', args: ['hello'] }]);
    const texts = p.$$('p').map((el) => el.textContent);
    assert.ok(texts.includes('Last saved: hello'), texts.join('|'));
    assert.ok(texts.includes('Total saves: 1'), texts.join('|'));
    assert.strictEqual(p.$('input').value, '', 'draft is cleared');
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  /** docs/components.md's Counter: an empty step is 0, never NaN (DC-06) */
  async counter() {
    const p = open('/counter');
    const buttons = p.$('[class="toolbar"]').querySelectorAll('button');
    await p.type('input', '5');
    buttons[1].click();
    buttons[1].click();
    buttons[0].click();
    await p.settle(20);
    assert.strictEqual(p.text('strong'), '5');
    await p.type('input', '');
    buttons[1].click();
    await p.settle(20);
    assert.strictEqual(p.text('strong'), '5', 'a step of "" is 0');
    await p.type('input', '12abc');
    buttons[1].click();
    await p.settle(20);
    assert.strictEqual(p.text('strong'), '5', 'and so is "12abc"');
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  /** Lists, conditionals, loops and helpers in browser code (DC-04, DC-05, DC-09, DC-16) */
  async lists() {
    const p = open('/lists');
    const items = () => p.$('[id="todos"]').querySelectorAll('li').map((li) => li.getAttribute('class') + ':' + li.textContent);
    assert.deepStrictEqual(items(), ['open:Write', 'done:Ship']);
    assert.strictEqual(p.text('[id="nums"]'), '312', 'a list shows as the server showed it');
    assert.strictEqual(p.text('[id="ok"]'), '');
    await p.click('[id="sum"]');
    assert.strictEqual(p.text('[id="total"]'), '4', 'for with continue: 3 + 1');
    assert.strictEqual(p.text('[id="ok"]'), '', 'a bool shows nothing, as on the server');
    assert.strictEqual(p.text('[id="nums"]'), '312', 'after an update too (DC-16)');
    await p.type('[id="draft"]', '  New ');
    await p.click('[id="add"]');
    assert.deepStrictEqual(items(), ['open:Write', 'done:Ship', 'open:New']);
    await p.click('[id="swap"]');
    assert.strictEqual(p.text('[id="label"]'), '2-1-40-1,234.50', 'tuple swap, parseInt catch 0, allocPrint, formatNumber');
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  /** Text boxes and selects have their value when the page has started, and in every re-render, in markup of every kind */
  async fields() {
    const p = open('/fields', true);
    const box = (id) => p.$('[id="' + id + '"]');
    const values = () => ['plain', 'block', 'inner', 'child', 'both', 'lines', 'none', 'yes', 'no'].map((id) => box(id).value).concat(p.$$('[class="row"]').map((el) => el.value), box('size-block').value);
    const saved = ['saved <text>', 'saved <text>', 'saved <text>', 'saved <text>', 'saved <text>', '\nsecond', '', '1', '', 'one', 'two', 'm'];
    assert.deepStrictEqual(values(), saved, 'as the server wrote them');
    // (the small DOM doesn't read a select's value from its options: the option that the server marked is what a browser shows)
    assert.deepStrictEqual(box('size').querySelectorAll('option').filter((o) => o.hasAttribute('selected')).map((o) => o.textContent), ['m']);
    const same = box('block');
    await p.click('[id="more"]');
    assert.strictEqual(p.text('[id="more"]'), '1');
    assert.deepStrictEqual(values(), saved, 'after a re-render');
    assert.strictEqual(box('block'), same, 'the same element');
    await p.type('[id="block"]', 'typed');
    assert.deepStrictEqual(values().slice(0, 5), ['typed', 'typed', 'typed', 'typed', 'typed']);
    await p.click('[id="new"]');
    assert.deepStrictEqual(values(), ['new', 'new', 'new', 'new', 'new', ...saved.slice(5, 11), 'l']);
    assert.strictEqual(box('size').value, 'l');
    assert.deepStrictEqual(['block', 'inner'].map((id) => box(id).defaultValue), ['new', 'new'], 'what a form\'s reset brings back');
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  /** A route parameter on the page, and a context shared with the layout (DC-10, DC-12) */
  async item() {
    const p = open('/items/abc');
    assert.strictEqual(p.text('[id="slug"]'), 'Item: abc');
    assert.strictEqual(p.text('[id="badge"]'), 'Cart (0)');
    await p.click('[id="addcart"]');
    assert.strictEqual(p.text('[id="incart"]'), 'In cart: 2');
    assert.strictEqual(p.text('[id="badge"]'), 'Cart (2)', 'the layout shows the same value');
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  /** Strings are text, whatever they hold (DC-11, DC-14) */
  async hostile() {
    const p = open('/hostile');
    assert.strictEqual(p.$('[id="hostile"]').getAttribute('data-pe-comp'), 'Hostile', 'the root is the markup, not a string');
    assert.strictEqual(p.text('[id="t"]'), '</i><b>bold</b>');
    assert.strictEqual(p.$('[id="t"]').getAttribute('class'), 'x" onmouseover="alert(1)');
    assert.strictEqual(p.$('[id="hostile"]').querySelectorAll('b').length, 0);
    assert.strictEqual(global.__pwn1, undefined);
    await p.click('[id="clr"]');
    assert.strictEqual(p.text('[id="t"]'), '', 'the island works');
    assert.strictEqual(p.text('[id="s"]'), '</script><script>window.__pwn1=1</script> ');
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  /** Live values start with what the server rendered (DC-15). The page then asks for the events from the beginning, so
   * one that came while the server was still making the page is told */
  async live() {
    const p = open('/live');
    assert.strictEqual(p.text('[id="status"]'), 'Idle');
    assert.strictEqual(p.text('[id="stock"]'), '7');
    const since = [];
    global.fetch = async (u) => {
      const url = new URL(String(u), 'http://localhost');
      if (url.pathname !== '/_lyn/live') return { ok: true, status: 200, headers: { get: () => 'application/json' }, text: async () => '{"ok":true,"result":8}' };
      since.push(url.searchParams.get('since'));
      const event = { id: 4, channel: 'stock', event: 'change', payload: null };
      return { ok: true, status: 200, headers: { get: () => null }, text: async () => JSON.stringify({ cursor: 4, events: since.length === 1 ? [event] : [] }) };
    };
    await window.__lyn.live.refresh();
    for (let i = 0; i < 50 && p.text('[id="stock"]') !== '8'; i++) await p.settle(20);
    assert.strictEqual(p.text('[id="stock"]'), '8', 'the value is asked for again');
    assert.strictEqual(since[0], '0');
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  /** lyn.liveJob follows a job that a click started, also when its events are older than the page's cursor */
  async liveJob() {
    const p = open('/live');
    const asked = [];
    const events = [
      { id: 5, channel: 'job:1-a', payload: { status: 'completed', percent: 100, message: '', result: '', found: true } },
      { id: 9, channel: 'job:daily-export', payload: 'Exported' },
    ];
    const pageFetch = global.fetch;
    global.fetch = async (u, opts) => {
      const url = new URL(String(u), 'http://localhost');
      if (url.pathname !== '/_lyn/live') return pageFetch(u, opts);
      const channels = url.searchParams.get('channels').split(',');
      const since = Number(url.searchParams.get('since'));
      asked.push(channels);
      const body = JSON.stringify({ cursor: 9, events: events.filter((e) => channels.includes(e.channel) && e.id > since) });
      return { ok: true, status: 200, headers: { get: () => null }, text: async () => body };
    };
    const until = async (sel, want) => {
      for (let i = 0; i < 100 && p.text(sel) !== want; i++) await p.settle(20);
      assert.strictEqual(p.text(sel), want);
    };
    window.__lyn.live.setIntervalMs(200);
    assert.strictEqual(p.text('[id="job"]'), 'pending 0');
    await window.__lyn.live.refresh();
    await until('[id="status"]', 'Exported');
    assert.ok(!asked[0].some((c) => c.startsWith('job:1')), 'no job is followed yet');
    await p.click('[id="first"]');
    await until('[id="job"]', 'completed 100');
    await p.click('[id="second"]');
    assert.strictEqual(p.text('[id="job"]'), 'pending 0', 'another job starts from the beginning');
    const before = asked.length;
    await window.__lyn.live.refresh();
    const last = asked[asked.length - 1];
    assert.ok(asked.length > before && last.includes('job:2-b') && !last.includes('job:1-a'), 'only the new job is followed');
    assert.strictEqual(p.text('[id="job"]'), 'pending 0');
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  /** A component whose script fails to load doesn't stop the others (one broken island never takes the page down) */
  async isolated() {
    const p = open('/isolated');
    await p.click('[id="tally"]');
    assert.strictEqual(p.text('[id="tally"]'), '1');
  },

  /** An island whose code throws on its first render is reported, and the islands before and after it work */
  async firstRender() {
    await brokenOnFirstRender(open('/first-render', true));
  },

  /** The same when each island hydrates as its component registers (the document had loaded) */
  async firstRenderLoaded() {
    await brokenOnFirstRender(open('/first-render', false));
  },

  /** One of three component scripts doesn't parse after SPA navigation: the others still run (as on a first load) */
  async navigating() {
    const p = open('/trio-home');
    await window.__lyn.navigate('/trio');
    await p.settle(30);
    assert.deepStrictEqual(p.fullLoads, [], 'swapped in place');
    assert.strictEqual(location.pathname, '/trio');
    assert.deepStrictEqual(failures(p), ['Broken: navigating: SyntaxError'], 'the broken script is reported once, with its component');
    assert.ok(await works(p, 'First'), 'the island before it works');
    assert.ok(await works(p, 'Third'), 'the island after it works');

    // As a browser runs an added <script>: its error isn't thrown to the code that added it, but fired on the window
    window.__lyn.evalScript = null;
    const body = document.body;
    const appendChild = body.appendChild;
    const prevented = [];
    body.appendChild = function (node) {
      const out = appendChild.call(this, node);
      if (node.tagName === 'SCRIPT' && !node.hasAttribute('type')) {
        try {
          (0, eval)(node.textContent);
        } catch (error) {
          const event = { type: 'error', error, message: String(error), defaultPrevented: false, preventDefault() { this.defaultPrevented = true; } };
          window.dispatchEvent(event);
          prevented.push(event.defaultPrevented);
        }
      }
      return out;
    };
    await window.__lyn.navigate('/trio-home');
    await p.settle(30);
    p.errors.length = 0;
    await window.__lyn.navigate('/trio-browser');
    await p.settle(30);
    assert.strictEqual(location.pathname, '/trio-browser');
    assert.deepStrictEqual(failures(p), ['Broken: navigating: SyntaxError'], 'reported once, from the error event');
    assert.deepStrictEqual(prevented, [true], 'and not also left to the browser as uncaught');
    assert.ok(await works(p, 'First'), 'the island before it works');
    assert.ok(await works(p, 'Third'), 'the island after it works');
  },

  /** One of three component scripts doesn't parse after a hot reload: the others still get their code */
  async hotReload() {
    const p = open('/hot');
    assert.strictEqual(window.__lyn.hmrMode(), 'poll');
    await p.settle(10);
    window.__lyn.hmrInterval = 1e9;
    assert.ok(await works(p, 'Broken'), 'all three work before the edit');
    assert.deepStrictEqual(p.errors, []);
    p.pages['/hot'] = p.pages['/hot-edited'];
    p.pages['/_lyn/hmr'].body = '{"code":"b","css":"a"}';
    assert.strictEqual(await window.__lyn.hmrCheck(), 'code');
    assert.deepStrictEqual(failures(p), ['Broken: hot reload: SyntaxError'], 'reported once, with its component');
    assert.ok(await works(p, 'First'), 'the island before it works');
    assert.ok(await works(p, 'Third'), 'the island after it works');
  },

  /** A keyed row that the browser moves keeps the focus (keepingFocus in blocks.js) */
  async focus() {
    const p = open('/focus');
    const order = () => p.$('[id="rows"]').querySelectorAll('input').map((el) => el.getAttribute('class')).join('');
    assert.strictEqual(order(), 'abc');
    for (const [name, after] of [['c', 'cab'], ['a', 'bca']]) {
      const input = p.$('[class="' + name + '"]');
      input.focus();
      await p.click('[id="rotate"]');
      // (the click on the button doesn't take the focus in the fake browser)
      assert.strictEqual(order(), after);
      // (assert.ok: a failed strictEqual would print two whole DOM trees)
      assert.ok(document.activeElement === input, 'the row ' + name + ' keeps the focus when it moves');
    }
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  /** Numbers as Zig's {d} writes them: {n}{n} stays "00", and an i64 past 2^53 keeps the server's text until it changes */
  async numbers() {
    const p = open('/numbers');
    const shown = () => ['nn', 'big', 'neg', 'clicks', 'pairs'].map((id) => p.text('[id="' + id + '"]')).join(' ');
    assert.strictEqual(shown(), '00 9007199254740993 -0 0 00', 'as the server wrote it');
    await p.click('[id="other"]');
    assert.strictEqual(shown(), '00 9007199254740993 -0 1 00', 'after hydration and an update of another value');
    await p.click('[id="one"]');
    await p.click('[id="small"]');
    assert.strictEqual(shown(), '11 5 -0 1 00', 'a value that changes is written');
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  /** Locals computed from state: if/else, switch, labeled blocks, orelse, captures, +=, loops, through other locals */
  async ifForms() {
    const p = open('/if/forms');
    const out = () => p.text('[id="out"]') + ' ' + p.$('[id="out"]').getAttribute('class');
    assert.strictEqual(out(), 'zero none zero zero zero zero nothing not yet no 1 6 0 l0 h0 0 items a off');
    await p.click('[id="inc"]');
    assert.strictEqual(out(), 'one some some small few one nothing not yet no 2 5 1 l0 h0 1 items b on');
    await p.click('[id="see"]');
    assert.strictEqual(p.text('[id="seen"]'), 'some', 'a handler reads what the local is now');
    await p.click('[id="inc"]');
    assert.strictEqual(out(), 'two many some big few ? big big big 30 4 2 l1 h1 2 items a on');
    await p.click('[id="inc"]');
    assert.strictEqual(out(), 'many many some big many ? big big big 40 3 2 l1 h1 3 items b on');
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  /** Markup in locals: chosen by state, with handlers, shown twice, in a list */
  async ifMarkup() {
    const p = open('/if/markup');
    const texts = () => ['hits', 'chosen', 'bars', 'twice', 'picked', 'plain', 'rows'].map((id) => p.text('[id="' + id + '"]')).join('|');
    assert.strictEqual(texts(), '0|zero|bar 0|00|none|plain|000');
    await p.click('[id="bar"]');
    assert.strictEqual(texts(), '10|zero|bar 10|1010|none|plain|000');
    await p.click('[id="inc"]');
    assert.strictEqual(texts(), '10|hit 1|bar 10|1010|1|plain|123');
    await p.click('[id="hit"]');
    assert.strictEqual(texts(), '11|hit 1|bar 11|1111|1|plain|123');
    p.$('[id="twice"]').querySelectorAll('i')[1].click();
    await p.settle(20);
    await p.click('[id="inc"]');
    assert.strictEqual(texts(), '111|hit 2|bar 111|111111|2|plainplain|246');
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  /** Returns decided by state switch both ways, with working handlers in each */
  async ifReturns() {
    const p = open('/if/returns');
    const through = async (id, sel, want) => {
      for (const text of want) {
        assert.strictEqual(p.text('[id="' + id + '"]'), text, id);
        await p.click('[id="' + id + '"]' + sel);
      }
    };
    assert.strictEqual(p.$('[id="early"]').tagName, 'SECTION');
    for (let i = 0; i < 2; i++) {
      p.$('[id="early"]').querySelector('button').click();
      await p.settle(20);
      assert.strictEqual(p.$('[id="early"]').tagName, 'BUTTON');
      await p.click('[id="early"]');
      assert.strictEqual(p.text('[id="early"]'), 'open');
    }
    await through('both', '', ['zero', 'one', 'back', 'zero']);
    await through('switch', '', ['zero', 'one', 'few', 'many', 'zero']);
    await through('found', '', ['Ada', 'nobody', 'Ada']);
    await through('nested', '', ['zero', 'one', 'two', 'zero']);
    await p.click('[id="gone"]');
    assert.ok(!p.$('[id="gone"]'), 'returned nothing');
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  /** What the server decides stays decided: a guest's page works without the admins' values */
  async ifGuest() {
    const p = open('/if/secrets');
    for (const id of 'bcdefghiklopqrstuv') for (let n = 0; n < 2; n++) await p.click('[id="' + id + '"]');
    assert.strictEqual(p.text('[id="b-line"]'), 'open');
    for (const id of 'cdeopqrv') assert.strictEqual(p.text('[id="' + id + '"]'), 'show');
    assert.strictEqual(p.text('[id="h"]'), 'no');
    assert.strictEqual(p.text('[id="s"]'), 'no');
    assert.strictEqual(p.text('[id="t"]'), 'no');
    assert.strictEqual(p.text('[id="u"]'), 'wrong');
    assert.strictEqual(p.text('[id="r-line"]'), 'closed closed');
    assert.strictEqual(p.text('[id="k-line"]'), '2');
    assert.ok(!p.$('[id="l-line"]'));
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  async ifAdmin() {
    const p = open('/if/admin');
    for (const id of 'abcdefghijklnopqrstuv') await p.click('[id="' + id + '"]');
    for (const id of 'acdehopqrstv') assert.strictEqual(p.text('[id="' + id + '"]'), 'SECRET-' + id);
    assert.strictEqual(p.text('[id="b-line"]'), 'SECRET-b');
    assert.strictEqual(p.text('[id="f-ok"]'), 'right');
    assert.strictEqual(p.text('[id="u"]'), 'right');
    assert.strictEqual(p.text('[id="g-name"]'), 'AdaSECRET-g 987654');
    assert.strictEqual(p.text('[id="i-line"]'), 'SECRET-i');
    assert.strictEqual(p.text('[id="r-line"]'), 'SECRET-r SECRET-r');
    assert.strictEqual(p.text('[id="j"]'), 'saved');
    assert.strictEqual(p.text('[id="k-line"]'), 'SECRET-k 1 SECRET-k');
    assert.strictEqual(p.text('[id="l-line"]'), 'SECRET-l');
    assert.strictEqual(p.text('[id="n"]'), 'seen');
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  async ifHeldGuest() {
    const p = open('/if/held');
    for (const id of 'abcdefghijklmnopqrstuv') {
      for (let n = 0; n < 2; n++) await p.click('[id="' + id + '"]');
      assert.strictEqual(p.text('[id="' + id + '"]'), 'no', id);
    }
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  async ifHeldAdmin() {
    const p = open('/if/held-admin');
    for (const id of 'abcdefghijklmnopqrstuv') {
      assert.strictEqual(p.text('[id="' + id + '"]'), 'no', id);
      await p.click('[id="' + id + '"]');
      assert.strictEqual(p.text('[id="' + id + '"]'), 'SECRET-' + id);
    }
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  async ifComparedGuest() {
    const p = open('/if/compared');
    for (const id of 'abcdefghijklmnopqrstuv') {
      for (let n = 0; n < 2; n++) await p.click('[id="' + id + '"]');
      assert.strictEqual(p.text('[id="' + id + '"]'), 'no', id);
    }
    assert.strictEqual(p.text('[id="open"]'), 'for everyone');
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  async ifComparedAdmin() {
    const p = open('/if/compared-admin');
    for (const id of 'abcdefghijklmnopqrstuv') {
      assert.strictEqual(p.text('[id="' + id + '"]'), 'no', id);
      await p.click('[id="' + id + '"]');
      assert.strictEqual(p.text('[id="' + id + '"]'), 'SECRET-' + id);
    }
    assert.strictEqual(p.text('[id="open"]'), 'no');
    await p.click('[id="open"]');
    assert.strictEqual(p.text('[id="open"]'), 'for everyone');
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  async ifTwiceGuest() {
    const p = open('/if/twice');
    for (const id of 'abcdefghijklmn') {
      for (let n = 0; n < 2; n++) await p.click('[id="' + id + '"]');
      assert.strictEqual(p.text('[id="' + id + '"]'), 'no', id);
    }
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  async ifTwiceAdmin() {
    const p = open('/if/twice-admin');
    for (const id of 'abcdefghijklmn') {
      assert.strictEqual(p.text('[id="' + id + '"]'), 'no', id);
      await p.click('[id="' + id + '"]');
      assert.strictEqual(p.text('[id="' + id + '"]'), 'SECRET-' + id);
    }
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  /** lyn.call with run() and at once, lyn.title from state, and lyn.navigate */
  async save() {
    const p = open('/save');
    await p.settle(20);
    assert.strictEqual(p.text('[id="count"]'), '12');
    assert.strictEqual(p.text('[id="counting"]'), 'success');
    assert.strictEqual(p.text('[id="status"]'), 'idle');
    await p.type('[id="draft"]', 'Trip');
    assert.strictEqual(p.document.title, 'Trip');
    await p.click('[id="save"]');
    assert.strictEqual(p.text('[id="status"]'), 'success');
    assert.strictEqual(p.text('[id="data"]'), 'Trip');
    assert.deepStrictEqual(p.calls.map((c) => c.fn), ['visits', 'saveDraft']);
    await p.click('[id="away"]'); // another site, and not .external: nothing happens
    assert.strictEqual(p.text('[id="status"]'), 'success');
    await p.click('[id="go"]');
    await p.settle(50);
    assert.strictEqual(p.text('[id="users"]'), 'Users');
    assert.strictEqual(p.document.title, 'Admin');
    assert.strictEqual(new URL(global.location.href).pathname, '/admin/users');
  },

  /** Going between two pages of one nested layout keeps the layout, and its state */
  async nestedLayouts() {
    const p = open('/admin/users');
    await p.click('[id="menu"]');
    assert.strictEqual(p.text('[id="menu"]'), 'Menu open');
    await p.click('[id="roles-link"]');
    await p.settle(50);
    assert.strictEqual(p.text('[id="roles"]'), 'Roles');
    assert.strictEqual(p.text('[id="menu"]'), 'Menu open');
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  /** Components of other files and the UI Kit's DataTable (DC-07, DC-08) */
  async shop() {
    const p = open('/shop');
    assert.strictEqual(p.text('[class="badge"]'), 'New');
    assert.strictEqual(p.text('[class="banner"]'), 'Free shipping on orders over $40.');
    const sort = p.$('[class="lyn-datatable"]').querySelectorAll('button')[0];
    assert.strictEqual(sort.textContent, 'Sort (ASC)');
    sort.click();
    await p.settle(20);
    assert.strictEqual(sort.textContent, 'Sort (DESC)');
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },
};

if (process.env.LYN_SCENARIO) {
  scenarios[process.argv[2]]().then(() => { console.log('ok'); process.exit(0); }, (e) => { console.log((e && e.stack) || String(e)); process.exit(1); });
} else {
  let failed = 0;
  for (const name of Object.keys(scenarios)) {
    const run = require('child_process').spawnSync(process.execPath, [__filename, name], { env: { ...process.env, LYN_SCENARIO: '1' }, timeout: 20000, encoding: 'utf8' });
    if (run.status === 0 && run.stdout.trim() === 'ok') continue;
    failed++;
    console.log(`${name}: ${run.error ? 'did not end' : run.stdout + run.stderr}`);
  }
  process.exit(failed ? 1 : 0);
}
