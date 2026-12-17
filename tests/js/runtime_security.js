'use strict';

// Scenarios of tests/runtime_test.zig: node runtime_security.js <scenario>. The folder holds what the Zig server gives a
// browser: the runtime (lyn.js, nav.js), components.js, the rendered islands (*.html) and whole pages (pages.json).
// What html={...} content can reach, and what navigation swaps in and runs (feedback/hardening-round2.md).

const assert = require('assert');
const fs = require('fs');
const path = require('path');
const file = (name) => path.join(__dirname, name);
const read = (name) => fs.readFileSync(file(name), 'utf8');
console.error = () => {};

// A browser's own closest and parentElement, which the name of a form control doesn't get in the way of: real says
// where a form sits whose parentNode a scenario replaced.
const real = new Map();
function nativeDom() {
  const up = (el) => { const p = real.has(el) ? real.get(el) : el.parentNode; return p && p.nodeType === 1 ? p : null; };
  Object.defineProperty(Node.prototype, 'parentElement', { configurable: true, get() { return up(this); } });
  global.Element = class Element {
    closest(selector) {
      for (let el = this; el; el = up(el)) if (el.matches(selector)) return el;
      return null;
    }
  };
}

function page(name, before) {
  const { install, settle } = require('./fake-dom.js');
  const b = install(read(name));
  if (before) before(b);
  nativeDom();
  require(file('lyn.js'));
  require(file('components.js'));
  return { ...b, settle };
}

const scenarios = {
  /** Island markers inside html={...}, as the server rendered it, are content and nothing else. */
  async markers() {
    const { $, $$, errors, settle } = page('counter.html');
    const count = () => $('[class="inc"]').textContent;
    $('[class="inc"]').click();
    await settle();
    assert.strictEqual(count(), '1', 'the island works');
    for (const planted of $$('[class="planted"]')) planted.click();
    await settle();
    assert.strictEqual(count(), '1', 'a planted data-pe-e gets no handler');
    assert.deepStrictEqual($$('[class="planted"]').map((el) => el.textContent), ['a', 'b'], 'and a planted island does not start');
    assert.strictEqual(errors.length, 0);
  },

  /** <form data-pe-id><input name="getAttribute"></form> in html={...} must not stop the page's islands. */
  async forms() {
    const { $, errors, settle } = page('forms.html', ({ $$ }) => {
      for (const form of $$('form')) for (const input of form.querySelectorAll('input')) form[input.getAttribute('name')] = input;
    });
    $('[class="inc"]').click();
    await settle();
    assert.strictEqual($('[class="inc"]').textContent, '1', 'the island around it started');
    assert.strictEqual(errors.length, 0);
  },

  /** data-pe-re in html={...} content (sanitizers keep data-*) must not run the row's own handlers. */
  async rows() {
    const { $, $$, errors, settle } = page('notes.html');
    const S = $('[data-pe-comp]').__peState;
    S.rows = [{ id: 3, body: '<b class="x">note</b><form class="f"><input name="parentElement"></form><div data-pe-html=""><u>nested</u></div>' }];
    await settle();
    const button = $$('button')[0];
    const target = button.getAttribute('data-pe-re');
    assert.ok(/^click:/.test(target), 'rows share one listener, which data-pe-re steers');
    const planted = $$('b')[0];
    const nested = $$('u')[0];
    planted.setAttribute('data-pe-re', target);
    nested.setAttribute('data-pe-re', target);
    nested.parentNode.setAttribute('data-pe-re', target);
    planted.click();
    nested.click();
    await settle();
    assert.deepStrictEqual(S.log.slice(), [], 'a click in the note runs no handler of the row');
    button.click();
    await settle();
    assert.deepStrictEqual(S.log.slice(), ['deleted 3'], 'the real button still works');
    // <form><input name="parentNode">: the form answers with its input, and a walk up by that property never ends
    const form = $$('form')[0];
    const input = form.querySelector('input');
    const ul = $('ul');
    real.set(form, form.parentNode);
    form.parentNode = input;
    for (const fn of ul.listeners.get('click')) fn({ type: 'click', target: input, currentTarget: ul });
    assert.strictEqual(S.log.length, 1);
    assert.strictEqual(errors.length, 0);
  },

  /** An element with id="__lynZ" is window.__lynZ until something is assigned there. */
  async zindex() {
    const clobbered = new (class HTMLElement {})();
    page('counter.html', () => { global.__lynZ = clobbered; });
    const first = __pe.zig.zIndexNext('modal');
    assert.strictEqual(typeof first, 'number');
    assert.ok(__pe.zig.zIndexNext('modal') > first, 'and it is kept from then on');
  },

  /**
   * __pe.h never makes a <script> (any case, SVG too) or a <base>, nor anything for what isn't a tag name: a port that
   * passed a tag from data would run it. Nothing is rendered for one, and it is reported once per component and name.
   */
  async tags() {
    const { $, errors, settle } = page('tags.html');
    const S = $('[data-pe-comp]').__peState;
    const tags = ['script', 'SCRIPT', 'svg:script', 'base', '#text', '', 'b'];
    S.tags = tags;
    await settle();
    const made = () => $('[class="out"]').children.map((el) => el.tagName + ':' + el.textContent).join(' ');
    assert.strictEqual(made(), 'B:x', 'only the <b> is made');
    assert.deepStrictEqual(global.document.body.querySelectorAll('script').map((el) => el.getAttribute('type')), ['application/json'], 'no <script> but the island state');
    const reported = () => errors.map((e) => e.component + ': ' + e.where);
    assert.deepStrictEqual(reported(), ['Tags: rendering <script>', 'Tags: rendering <svg:script>', 'Tags: rendering <base>', 'Tags: rendering <#text>', 'Tags: rendering <>']);
    S.tags = tags.concat(['i']);
    await settle();
    assert.strictEqual(made(), 'B:x I:x', 'the island goes on working');
    assert.strictEqual(errors.length, 5, 'each name is reported once');
  },

  /** Only pages are swapped in, and of their scripts only those that their own policy would run. */
  async navigation() {
    const { installBrowser, settle } = require('./fake-browser.js');
    const pages = JSON.parse(read('pages.json'));
    const pwn = 'global.pwned = (global.pwned || 0) + 1;';
    const copy = (headers, body) => ({ status: 200, headers: { ...pages['/about'].headers, ...headers }, body });
    const evil = pages['/about'].body.replace('</body>', `<script data-lyn-components>${pwn}</script></body>`);
    pages['/upload'] = copy({ 'Content-Disposition': 'attachment; filename="cv.html"' }, evil);
    pages['/sandboxed'] = copy({ 'Content-Security-Policy': "default-src 'none'; sandbox" }, evil);
    pages['/injected'] = copy({ 'Content-Security-Policy': "script-src 'self' 'nonce-r4nd0m'" }, evil
      .replace('</head>', `<script>${pwn}</script><script src="/plain.js"></script></head>`)
      .replace('</body>', `<script data-lyn-components nonce="guess">${pwn}</script>`
        + '<script data-lyn-components nonce="r4nd0m">global.allowed = true;</script></body>'));
    const b = installBrowser(pages, '/');
    b.start(file('lyn.js'));
    await window.__lyn.navigate('/about');
    await settle();
    assert.strictEqual(location.pathname, '/about', 'navigation works');
    await window.__lyn.navigate('/');
    await settle();
    assert.strictEqual(location.pathname, '/');
    for (const url of ['/upload', '/sandboxed']) {
      await window.__lyn.navigate(url);
      await settle();
      assert.strictEqual(global.pwned, undefined, url + ' runs no script');
      assert.deepStrictEqual(b.fullLoads, ['https://app.test' + url], url + ' is left to the browser');
      assert.strictEqual(location.pathname, '/');
      b.fullLoads.length = 0;
    }
    await window.__lyn.navigate('/injected');
    await settle();
    assert.strictEqual(location.pathname, '/injected', 'the page itself is shown');
    assert.strictEqual(global.pwned, undefined, "a script without the nonce of the page's policy does not run");
    assert.strictEqual(global.allowed, true, 'one with it does');
    const added = b.$$('script[src="/plain.js"]')[0];
    assert.ok(added && added.getAttribute('nonce') === null, "a script file without a nonce does not get this page's");
    assert.ok(!b.$$('script').some((s) => s.parentNode === document.head && /pwned/.test(s.textContent)), 'nor is an inline one added to the head');
    await window.__lyn.navigate('/about');
    await settle();
    assert.strictEqual(location.pathname, '/about');
    assert.strictEqual(b.fullLoads.length, 0, 'pages without such a policy are swapped in as before');
  },
};

// A walk round in circles must end as a failure, not as a hung test run: it blocks timers, so a parent process waits
if (process.env.LYN_SCENARIO) {
  scenarios[process.argv[2]]().then(() => console.log('ok'), (e) => { console.log((e && e.stack) || String(e)); process.exit(1); });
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
