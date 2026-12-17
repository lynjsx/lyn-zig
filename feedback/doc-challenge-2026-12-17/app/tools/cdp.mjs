// Minimal headless-Chrome CDP driver. Usage: node cdp.mjs plan.json
// plan: {"steps":[{"nav":"http://..."},{"wait":300},{"click":"#id"},{"type":["#id","text"]},{"eval":"js expr"}]}
import { spawn } from 'node:child_process';
import fs from 'node:fs';

const PORT = Number(process.env.CDP_PORT || 9269);
const plan = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
const profile = '/private/tmp/claude-501/s/977337805110/scratchpad/zigtools/chrome-profile-' + PORT;
const chrome = spawn('/Applications/Google Chrome.app/Contents/MacOS/Google Chrome', [
  '--headless=new', `--remote-debugging-port=${PORT}`, `--user-data-dir=${profile}`,
  '--no-first-run', '--no-default-browser-check', '--disable-gpu', 'about:blank'], { stdio: 'ignore' });
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
let wsUrl;
for (let i = 0; i < 50; i++) {
  try { const r = await fetch(`http://127.0.0.1:${PORT}/json/list`); const j = await r.json(); const p = j.find(t => t.type === 'page'); if (p) { wsUrl = p.webSocketDebuggerUrl; break; } } catch {}
  await sleep(200);
}
if (!wsUrl) { console.log('no chrome'); chrome.kill(); process.exit(1); }
const ws = new WebSocket(wsUrl);
await new Promise(r => ws.onopen = r);
let id = 0; const pending = new Map(); const logs = [];
ws.onmessage = (m) => {
  const d = JSON.parse(m.data);
  if (d.id && pending.has(d.id)) { pending.get(d.id)(d); pending.delete(d.id); return; }
  if (d.method === 'Runtime.consoleAPICalled') logs.push(`console.${d.params.type}: ` + d.params.args.map(a => a.value ?? a.description ?? '').join(' '));
  if (d.method === 'Runtime.exceptionThrown') logs.push('EXCEPTION: ' + (d.params.exceptionDetails.exception?.description || d.params.exceptionDetails.text));
  if (d.method === 'Log.entryAdded') logs.push(`log.${d.params.entry.level}: ${d.params.entry.text} ${d.params.entry.url || ''}`);
};
const send = (method, params = {}) => new Promise(r => { const i = ++id; pending.set(i, r); ws.send(JSON.stringify({ id: i, method, params })); });
await send('Runtime.enable'); await send('Page.enable'); await send('Log.enable');
const evalJs = async (expr) => { const r = await send('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true }); if (r.result?.exceptionDetails) return 'EVAL-ERROR: ' + (r.result.exceptionDetails.exception?.description || r.result.exceptionDetails.text); return r.result?.result?.value; };
const out = [];
for (const s of plan.steps) {
  const t0 = Date.now();
  if (s.nav) { await send('Page.navigate', { url: s.nav }); await sleep(s.settle ?? 800); out.push({ nav: s.nav }); }
  else if (s.wait) await sleep(s.wait);
  else if (s.click) { const v = await evalJs(`(()=>{const el=document.querySelector(${JSON.stringify(s.click)}); if(!el) return 'NO-ELEMENT'; el.click(); return 'clicked'})()`); await sleep(s.settle ?? 150); out.push({ click: s.click, r: v }); }
  else if (s.type) { const [sel, text] = s.type; const v = await evalJs(`(()=>{const el=document.querySelector(${JSON.stringify(sel)}); if(!el) return 'NO-ELEMENT'; el.value=${JSON.stringify(text)}; el.dispatchEvent(new Event('input',{bubbles:true})); el.dispatchEvent(new Event('change',{bubbles:true})); return 'typed'})()`); await sleep(s.settle ?? 150); out.push({ type: sel, r: v }); }
  else if (s.eval) { const v = await evalJs(s.eval); out.push({ eval: s.label || s.eval.slice(0, 80), r: v, ms: Date.now() - t0 }); }
}
console.log(JSON.stringify({ out, logs }, null, 1));
ws.close(); chrome.kill();
process.exit(0);
