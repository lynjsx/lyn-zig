// Breakpoints in .lynz files: the source maps of `lynz serve`, none in production, serve --reuse, and the files of
// `lynz new` for VS Code.   node tests/js/debug.mjs [path of lynz]   (`zig build debug`)
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const lynz = path.resolve(process.argv[2] ?? path.join(root, 'zig-out/bin/lynz'));
const tmp = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'lynz debug-')));
const B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

/** [generated line, source line, source column], from 0 */
function decode(mappings) {
  const at = [0, 0, 0, 0], out = [];
  mappings.split(';').forEach((l, line) => {
    at[0] = 0;
    for (const s of l.split(',').filter(Boolean)) {
      let k = 0, v = 0, shift = 0;
      for (const c of s) {
        const d = B64.indexOf(c);
        v |= (d & 31) << shift;
        shift += 5;
        if (!(d & 32)) { at[k++] += v & 1 ? -(v >> 1) : v >> 1; v = shift = 0; }
      }
      out.push([line, at[2], at[3]]);
    }
  });
  return out;
}

const { APP_PORT, APP_ENV, LYN_ENV, ...clean } = process.env;
const running = new Set();
function start(cmd, args, opts = {}) {
  const { env, ...rest } = opts;
  const p = spawn(cmd, args, { stdio: ['pipe', 'pipe', 'pipe'], env: { ...clean, LYN_ZIG_ROOT: root, ...env }, ...rest });
  const s = { log: '', p, ended: new Promise(r => p.on('close', code => { running.delete(s); r(code); })) };
  running.add(s);
  for (const o of [p.stdout, p.stderr]) o.on('data', d => { s.log += d; });
  s.until = re => new Promise((ok, no) => {
    const look = () => { const m = s.log.match(re); if (m) ok(m); return m; };
    if (look()) return;
    for (const o of [p.stdout, p.stderr]) o.on('data', look);
    s.ended.then(code => look() || no(new Error(`ended with ${code} before ${re}:\n${s.log}`)));
  });
  s.stop = async () => { p.kill('SIGTERM'); return s.ended; };
  return s;
}
const run = async (args, opts) => { const s = start(lynz, args, opts); const code = await s.ended; return { code, out: s.log }; };
const freePort = () => new Promise(r => { const s = net.createServer().listen(0, '127.0.0.1', () => { const { port } = s.address(); s.close(() => r(port)); }); });
const get = async (port, at) => { const res = await fetch(`http://127.0.0.1:${port}${at}`); return { text: await res.text(), headers: res.headers }; };
const scripts = html => [...html.matchAll(/<script data-lyn-components>\n([^]*?)\n<\/script>/g)].map(m => m[1]).filter(c => c.includes('register('));

const SOURCE = `const lyn = @import("lyn");

pub fn secretOf(n: i64) i64 {
    return if (n > 987654) 1 else 2;
}

pub fn Index() lyn.Node {
    var count = lyn.state(0);
    var level = lyn.state("low");
    if (count > 2) {
        level = "high";
    }
    return (
        <main>ñ {level}
            <button onClick={() => count += 1}>{count}</button> ñ <i onClick={() => { count = 5; }}>five</i>
            <button onClick={(e) => {
                var n: i64 = 3;
                for (0..2) |_| {
                    n += 1;
                }
                if (n > 4) {
                    count = n;
                } else {
                    count = secretOf(n);
                }
            }}>six</button>
            {if (count > 1) <b onClick={() => count = 1}>many</b> else null}
            <Other />
        </main>
    );
}
`;

try {
  // ---- lynz new: the files for VS Code ----
  const dir = path.join(tmp, 'app'), vs = path.join(dir, '.vscode');
  assert.equal((await run(['new', dir])).code, 0);
  const read = f => JSON.parse(fs.readFileSync(path.join(vs, f), 'utf8'));
  const { configurations } = read('launch.json'), { tasks } = read('tasks.json');
  assert.equal(read('settings.json')['debug.allowBreakpointsEverywhere'], true);
  assert.deepEqual(configurations.map(c => [c.name, c.type]), [['Lyn: browser only', 'chrome']]);
  for (const c of configurations) assert.ok(tasks.some(t => t.label === c.preLaunchTask), `the task of ${c.name}`);
  const port = fs.readFileSync(path.join(dir, '.env'), 'utf8').match(/APP_PORT=(\d+)/)[1];
  assert.equal(configurations[0].url, `http://127.0.0.1:${port}`, 'the browser opens the port of .env');
  const task = tasks.find(t => t.label === 'lyn serve');
  assert.ok(task.isBackground && task.command === 'lynz serve --reuse');
  const ready = new RegExp(task.problemMatcher.background.endsPattern, 'm');
  fs.writeFileSync(path.join(vs, 'launch.json'), '{"mine": true}');
  assert.equal((await run(['new', dir, '--force'])).code, 0);
  assert.deepEqual(read('launch.json'), { mine: true }, 'an existing file is kept');

  fs.writeFileSync(path.join(dir, 'ui/pages/index.lynz'), SOURCE);
  fs.writeFileSync(path.join(dir, 'ui/components/Other.lynz'), 'const lyn = @import("lyn");\npub fn Other() lyn.Node {\n    var n = lyn.state(1);\n    return (<u onClick={() => n += 1}>{n}</u>);\n}\n');

  // ---- a port that another program has ----
  const stranger = http.createServer((_, res) => res.end('{}')).listen(0, '127.0.0.1');
  await new Promise(r => stranger.on('listening', r));
  const taken = await run(['serve', dir, '--port', String(stranger.address().port), '--reuse']);
  stranger.close();
  assert.equal(taken.code, 1);
  assert.match(taken.out, /already in use by another server.*--port/);
  assert.doesNotMatch(taken.out, /building|listening/);

  // ---- the development server ----
  const at = await freePort(), args = ['serve', dir, '--port', String(at), '--reuse'];
  const s = start(lynz, args);
  await s.until(ready);
  const dev = scripts((await get(at, '/')).text);
  assert.equal(dev.length, 2, 'each component is a script of its own');
  const code = dev.find(c => c.includes('register("Index"')), lines = code.split('\n');
  assert.match(code, /\/\/# sourceURL=lyn:\/\/\/\S+\/ui\/pages\/index\.lynz\.Index\.js\n/);
  const map = JSON.parse(Buffer.from(code.match(/sourceMappingURL=data:application\/json;base64,(\S+)/)[1], 'base64'));
  assert.deepEqual(map.sources.map(u => fileURLToPath(u)), [path.join(dir, 'ui/pages/index.lynz')]);
  assert.ok(!map.sourcesContent && !code.includes('987654'), 'the map holds no text of the file');
  const found = decode(map.mappings), text = SOURCE.split('\n');
  const of = (line, col) => found.filter(f => f[1] === line - 1 && (col === undefined || f[2] === col)).map(f => lines[f[0]]);
  const line = t => text.findIndex(l => l.includes(t)) + 1;
  for (const [t, want] of [
    ['if (count > 2)', /^if \(/], ['level = "high"', /^level = "high";/], ['var n: i64 = 3', /^let n = 3;/], ['for (0..2)', /^\{const /], ['n += 1;', /^n \+= 1;/],
    ['if (n > 4)', /^if \(/], ['count = n;', /^__s\.count = n;/], ['count = secretOf', /^__s\.count = \(await __lyn\.callServer/], ['<b onClick', /^__s\.count = 1;/],
  ]) assert.ok(of(line(t)).length === 1 && want.test(of(line(t))[0]), `${t}: ${of(line(t))}`);
  // (two handlers on a line, after a letter of two bytes)
  const both = line('five</i>');
  assert.deepEqual(of(both, text[both - 1].indexOf('count += 1')), ['__s.count += 1;']);
  assert.deepEqual(of(both, text[both - 1].indexOf('count = 5')), ['__s.count = 5;']);
  const handlers = found.filter(f => f[1] >= 12).map(f => lines[f[0]]);
  assert.ok(handlers.length > 8);
  for (const l of handlers) assert.doesNotMatch(l, /register|guard|texts:|\$d\d|fn:/, 'no line of a handler runs when the page loads');

  // ---- serve --reuse ----
  assert.deepEqual(await run(args), { code: 0, out: `Already running at http://127.0.0.1:${at}\n` });
  assert.match(`Already running at http://127.0.0.1:${at}`, ready);
  const again = await run(args.slice(0, -1));
  assert.ok(again.code === 1 && /already in use/.test(again.out), again.out);
  const other = path.join(tmp, 'other');
  assert.equal((await run(['new', other])).code, 0);
  const wrong = await run(['serve', other, '--port', String(at), '--reuse']);
  assert.ok(wrong.code === 1 && /already in use/.test(wrong.out), wrong.out);
  assert.match((await get(at, '/_lyn/hmr')).headers.get('x-lyn-project'), /^[0-9a-f]{16}$/, 'a hash, not the folder');
  await s.stop();

  // (a port that another program takes during the build)
  const late = start(lynz, ['serve', dir, '--port', String(at)]);
  await late.until(/building/);
  const thief = net.createServer().listen(at, '127.0.0.1');
  assert.equal(await late.ended, 1);
  assert.match(late.log, /already in use by another server/);
  assert.doesNotMatch(late.log, /listening/);
  thief.close();

  // ---- production ----
  // (even the program that the development server built: it has the maps in it)
  const exe = path.join(dir, '.lyn-cache/app/zig-out/bin/app'), live = await freePort();
  const prod = start(exe, ['--port', String(live)], { cwd: dir, env: { LYN_ENV: 'production', APP_SECRET: 'k'.repeat(40) } });
  await prod.until(/server listening on/);
  const html = (await get(live, '/')).text, shipped = scripts(html);
  assert.doesNotMatch(html, /sourceMap|sourceURL|\x01|\x02/);
  assert.equal(shipped.length, 2);
  const bare = t => t.replace(/\/\/# .*/g, '').replace(/\n/g, '');
  assert.deepEqual(dev.map(bare), shipped, 'the same code, without the new lines');
  assert.equal((await get(live, '/_lyn/hmr')).headers.get('x-lyn-project'), null);
  await prod.stop();
  const built = path.join(tmp, 'built');
  assert.equal((await run(['compile', dir, `--app-out=${built}`])).code, 0);
  const zig = fs.readFileSync(path.join(built, 'gen/pages/index.zig'), 'utf8');
  assert.ok(zig.includes('.js = "') && !/debug_js|sourceMap|\\x01/.test(zig), 'what lynz build compiles has no maps');
  console.log('Debugging: ok');
} finally {
  for (const s of running) s.p.kill('SIGTERM');
  await Promise.all([...running].map(s => s.ended));
  fs.rmSync(tmp, { recursive: true, force: true });
}
