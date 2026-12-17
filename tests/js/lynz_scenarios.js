'use strict';

// Scenarios of tests/lynz_test.zig: pages of tests/lynz/app as the app lynz builds from them renders them (pages.json),
// the browser runtime (lyn.js, nav.js) and the answers of the app's server functions (rpc.json), in a fake browser.
// node lynz_scenarios.js runs each scenario in a process of its own.

const assert = require('assert');
const path = require('path');
const fs = require('fs');
const file = (name) => path.join(__dirname, name);
console.error = () => {};

function open(url) {
  const pages = JSON.parse(fs.readFileSync(file('pages.json'), 'utf8'));
  const answers = JSON.parse(fs.readFileSync(file('rpc.json'), 'utf8'));
  const { installBrowser, settle } = require('./fake-browser.js');
  const b = installBrowser(pages, url);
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
  b.start(file('lyn.js'));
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
  return { ...b, calls, text, type, click, settle };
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

  /** Live values start with what the server rendered (DC-15) */
  async live() {
    const p = open('/live');
    assert.strictEqual(p.text('[id="status"]'), 'Idle');
    assert.strictEqual(p.text('[id="stock"]'), '7');
    assert.strictEqual(p.errors.length, 0, JSON.stringify(p.errors));
  },

  /** A component whose script fails to load doesn't stop the others (one broken island never takes the page down) */
  async isolated() {
    const p = open('/isolated');
    await p.click('[id="tally"]');
    assert.strictEqual(p.text('[id="tally"]'), '1');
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
