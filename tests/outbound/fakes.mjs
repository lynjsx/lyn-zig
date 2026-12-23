// Servers on this machine with a throwaway certificate, and the Zig program (argv[2]) that talks to them.
// Needs node and openssl: without one of them the test is skipped.
import { execFileSync, spawn } from 'node:child_process';
import { createHash, createHmac } from 'node:crypto';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { createServer as httpServer } from 'node:http';
import { createServer as httpsServer } from 'node:https';
import { createServer as tcpServer } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import tls from 'node:tls';
import assert from 'node:assert/strict';

const dir = mkdtempSync(join(tmpdir(), 'lyn-outbound-'));
const problems = [];
const check = (f) => (...args) => { try { return f(...args); } catch (e) { problems.push(e.stack); throw e; } };
try {
  const ssl = (...a) => execFileSync('openssl', a, { cwd: dir, stdio: 'ignore' });
  try { ssl('version'); } catch { console.log('skipped: no openssl'); process.exit(0); }
  for (const ca of ['ca', 'other']) ssl('req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', `${ca}.key`, '-out', `${ca}.pem`, '-days', '2', '-subj', `/CN=Lyn test ${ca}`);
  execFileSync('sh', ['-c', 'printf "subjectAltName=DNS:localhost\\nbasicConstraints=CA:FALSE\\n" > ext'], { cwd: dir });
  ssl('req', '-newkey', 'rsa:2048', '-nodes', '-keyout', 'srv.key', '-out', 'srv.csr', '-subj', '/CN=localhost');
  ssl('x509', '-req', '-in', 'srv.csr', '-CA', 'ca.pem', '-CAkey', 'ca.key', '-CAcreateserial', '-out', 'srv.pem', '-days', '2', '-extfile', 'ext');
  const cert = { key: readFileSync(join(dir, 'srv.key')), cert: readFileSync(join(dir, 'srv.pem')) };

  const port = (s) => s.address().port;
  const up = (s) => new Promise((ok) => s.listen(0, 'localhost', () => ok(s)));
  const seen = { resend: 0, postmark: 0, mailgun: 0, smtp: 0 };
  const objects = new Map();
  const sha = (x) => createHash('sha256').update(x).digest('hex');
  const mac = (k, x) => createHmac('sha256', k).update(x).digest();
  const s3key = (date) => ['eu-west-1', 's3', 'aws4_request'].reduce(mac, mac('AWS4SK', date));
  let securePort, plainPort;

  const answer = check((req, res, body) => {
    const u = new URL(req.url, 'https://x');
    const json = (v, status = 200) => { res.writeHead(status, { 'Content-Type': 'application/json' }); res.end(JSON.stringify(v)); };
    const to = (l) => { res.writeHead(302, { Location: l }); res.end(); };
    const auth = req.headers.authorization;
    assert.equal(req.headers.host, `localhost:${req.socket.localPort}`);
    switch (u.pathname) {
      case '/hello': res.setHeader('X-Test', 'yes'); return res.end('hello over TLS');
      case '/big': for (let i = 0; i < 30; i++) res.write('x'.repeat(100000)); return res.end();
      case '/slow': return res.write('a');
      case '/echo': assert.equal(req.headers['content-type'], 'application/json'); return json({ echo: JSON.parse(body) });
      case '/to-auth': return to('auth');
      case '/auth': return res.end(auth ?? 'none');
      case '/to-tls': return to(`https://localhost:${securePort}/auth`);
      case '/to-plain': return to(`http://localhost:${plainPort}/auth`);
      case '/loop': return to('/loop');
      case '/emails': {
        if (auth !== 'Bearer key-1') return json({ message: 'no' }, 401);
        const m = JSON.parse(body);
        assert.deepEqual([m.from, m.to, m.subject, m.html, m.text], ['App <app@example.com>', 'ada@example.com', 'Hi — you', '<p>x</p>', 'x']);
        assert.equal(Buffer.from(m.attachments[0].content, 'base64').toString(), 'attached');
        seen.resend++;
        return json({ id: '1' });
      }
      case '/email': {
        if (req.headers['x-postmark-server-token'] !== 'key-1') return json({ Message: 'no' }, 401);
        const m = JSON.parse(body);
        assert.deepEqual([m.From, m.To, m.Subject, m.HtmlBody, m.Attachments[0].Name], ['App <app@example.com>', 'ada@example.com', 'Hi — you', '<p>x</p>', 'a.txt']);
        seen.postmark++;
        return json({ ErrorCode: 0 });
      }
      case '/v3/mg.example.com/messages': {
        if (auth !== 'Basic ' + Buffer.from('api:key-1').toString('base64')) return json({ message: 'no' }, 401);
        const b = /boundary=(.+)/.exec(req.headers['content-type'])[1];
        const parts = body.toString().split('--' + b);
        assert.equal(parts.at(-1), '--\r\n');
        assert.ok(parts.some((x) => x.includes('name="subject"\r\n\r\nHi — you\r\n')));
        assert.ok(parts.some((x) => x.includes('filename="a.txt"') && x.endsWith('\r\n\r\nattached\r\n')));
        seen.mailgun++;
        return json({ id: '1' });
      }
      case '/oauth/token': {
        const f = new URLSearchParams(body.toString());
        assert.equal(f.get('client_secret'), 's3cret');
        assert.equal(f.get('redirect_uri'), 'https://app.example/cb');
        const challenge = createHash('sha256').update(f.get('code_verifier')).digest('base64url');
        if (f.get('code') !== 'good-' + challenge) return json({ error: 'bad_verification_code' });
        return json({ access_token: 'tok', token_type: 'bearer' });
      }
      case '/oauth/user': assert.equal(auth, 'Bearer tok'); return json({ id: 583231, login: 'octo', email: 'typed@example.com' });
      case '/oauth/user/emails': return json([{ email: 'old@example.com', primary: false, verified: true }, { email: 'checked@example.com', primary: true, verified: true }]);
    }
    if (u.pathname.startsWith('/files/')) {
      const path = req.url.split('?')[0];
      const key = decodeURIComponent(path);
      let canonical, sig, date, hash;
      if (u.searchParams.has('X-Amz-Signature')) {
        sig = u.searchParams.get('X-Amz-Signature');
        date = u.searchParams.get('X-Amz-Date');
        const q = req.url.split('?')[1].split('&').filter((x) => !x.startsWith('X-Amz-Signature=')).sort().join('&');
        canonical = `GET\n${path}\n${q}\nhost:${req.headers.host}\n\nhost\nUNSIGNED-PAYLOAD`;
      } else {
        sig = /Signature=(\w+)/.exec(auth)[1];
        date = req.headers['x-amz-date'];
        hash = sha(body);
        assert.equal(req.headers['x-amz-content-sha256'], hash);
        canonical = `${req.method}\n${path}\n\nhost:${req.headers.host}\nx-amz-content-sha256:${hash}\nx-amz-date:${date}\n\nhost;x-amz-content-sha256;x-amz-date\n${hash}`;
      }
      const t = Date.parse(date.replace(/(\d{4})(\d\d)(\d\d)T(\d\d)(\d\d)(\d\d)Z/, '$1-$2-$3T$4:$5:$6Z'));
      assert.ok(Math.abs(Date.now() - t) < 60000, 'the date of the request');
      const day = date.slice(0, 8);
      const want = mac(s3key(day), `AWS4-HMAC-SHA256\n${date}\n${day}/eu-west-1/s3/aws4_request\n${sha(canonical)}`).toString('hex');
      if (sig !== want) { res.writeHead(403); return res.end('<Error><Code>SignatureDoesNotMatch</Code></Error>'); }
      if (req.method === 'PUT') { objects.set(key, body); return res.end(); }
      if (req.method === 'DELETE') { objects.delete(key); res.writeHead(204); return res.end(); }
      if (!objects.has(key)) { res.writeHead(404); return res.end(); }
      return res.end(objects.get(key));
    }
    res.writeHead(404);
    res.end();
  });
  const collect = (req, res) => { const c = []; req.on('data', (d) => c.push(d)); req.on('end', () => answer(req, res, Buffer.concat(c))); };

  const lines = (sock, on) => { let buf = ''; sock.on('data', (d) => { buf += d.toString('latin1'); let i; while ((i = buf.indexOf('\r\n')) >= 0) { const l = buf.slice(0, i); buf = buf.slice(i + 2); if (on(l) === 'stop') return; } }); sock.on('error', () => {}); };
  const smtp = (sock, secure, greet = true) => {
    const say = (s) => sock.write(s + '\r\n');
    let data = null;
    if (greet) say('220 fake ESMTP');
    lines(sock, check((l) => {
      if (data !== null) {
        if (l !== '.') { data.push(l); return; }
        assert.ok(data.some((x) => /^Date: \w{3}, \d+ \w{3} \d{4} /.test(x)));
        assert.ok(data.includes('Subject: =?utf-8?B?' + Buffer.from('Hi — you').toString('base64') + '?='));
        seen.smtp++;
        data = null;
        return say('250 queued');
      }
      if (l.startsWith('EHLO')) return say(secure ? '250-fake\r\n250 AUTH LOGIN' : '250-fake\r\n250-STARTTLS\r\n250 AUTH PLAIN LOGIN');
      if (l === 'STARTTLS') {
        say('220 go');
        sock.removeAllListeners('data');
        smtp(new tls.TLSSocket(sock, { isServer: true, ...cert }), true, false);
        return 'stop';
      }
      assert.ok(secure, 'in the clear: ' + l);
      if (l === 'AUTH LOGIN') return say('334 VXNlcm5hbWU6');
      if (l === 'dQ==') return say('334 UGFzc3dvcmQ6');
      if (l === 'cA==') return say('235 welcome');
      if (l === 'DATA') { data = []; return say('354 go on'); }
      if (l === 'QUIT') { say('221 bye'); return sock.end(); }
      return say('250 ok');
    }));
  };

  const redis = (sock) => {
    let buf = Buffer.alloc(0), open = false, db = 0;
    sock.on('error', () => {});
    sock.on('data', (d) => {
      buf = Buffer.concat([buf, d]);
      for (;;) {
        const args = []; let i = 0;
        const num = () => { const e = buf.indexOf('\r\n', i); if (e < 0) return null; const n = parseInt(buf.slice(i + 1, e)); i = e + 2; return n; };
        const n = buf.length ? num() : null;
        if (n === null) return;
        for (let k = 0; k < n; k++) { const len = num(); if (len === null || buf.length < i + len + 2) return; args.push(buf.slice(i, i + len).toString('latin1')); i += len + 2; }
        buf = buf.slice(i);
        const [cmd, ...a] = args;
        if (cmd === 'AUTH') { open = a[0] === 'pw'; sock.write(open ? '+OK\r\n' : '-WRONGPASS invalid ' + a[0] + '\r\n'); continue; }
        if (!open) { sock.write('-NOAUTH\r\n'); continue; }
        const key = db + a[0];
        if (cmd === 'SELECT') { db = +a[0]; sock.write('+OK\r\n'); }
        else if (cmd === 'SET') { store.set(key, a[1]); assert.equal(a[2], 'EX'); sock.write('+OK\r\n'); }
        else if (cmd === 'GET') { const v = store.get(key); sock.write(v === undefined ? '$-1\r\n' : `$${v.length}\r\n${v}\r\n`, 'latin1'); }
        else if (cmd === 'DEL') sock.write(`:${store.delete(key) ? 1 : 0}\r\n`);
        else if (cmd === 'EVAL' && a[1] === '0') { // the cache's own script: SCAN with a pattern, and DEL of what it finds
          assert.match(a[0], /'SCAN', n, 'MATCH', ARGV\[1\].*'DEL', k/);
          const like = new RegExp('^' + a[2].replace(/\\?[^]/g, (c) => c === '*' ? '[^]*' : c === '?' ? '[^]' : (c.length > 1 ? c[1] : c).replace(/[^\w]/, '\\$&')) + '$');
          for (const k of [...store.keys()]) if (k.startsWith(String(db)) && like.test(k.slice(String(db).length))) store.delete(k);
          sock.write(':1\r\n');
        }
        else if (cmd === 'INCRBY' || cmd === 'EVAL') { const [k, by] = cmd === 'EVAL' ? [db + a[2], a[3]] : [key, a[1]]; const v = +(store.get(k) ?? 0) + +by; store.set(k, String(v)); sock.write(`:${v}\r\n`); }
        else sock.write('-ERR unknown\r\n');
      }
    });
  };
  const store = new Map();

  const secure = await up(httpsServer(cert, collect));
  const plain = await up(httpServer(collect));
  securePort = port(secure); plainPort = port(plain);
  const servers = [secure, await up(tcpServer((s) => smtp(s, false))), await up(tls.createServer(cert, (s) => smtp(s, true))), await up(tcpServer(redis)), await up(tls.createServer(cert, redis)), plain];
  for (const s of servers) s.on('tlsClientError', () => {});
  const child = spawn(process.argv[2], [...servers.map((s) => String(port(s))), dir], { stdio: 'inherit' });
  const code = await new Promise((ok) => child.on('exit', (c) => ok(c ?? 1)));
  assert.deepEqual(problems, []);
  assert.equal(code, 0, 'the program failed');
  assert.deepEqual(seen, { resend: 1, postmark: 1, mailgun: 1, smtp: 2 });
  console.log('ok');
  process.exitCode = 0;
} catch (e) {
  console.error(problems.join('\n'));
  console.error(e);
  process.exitCode = 1;
} finally {
  for (const f of ['ca.key', 'ca.pem', 'ca.srl', 'other.key', 'other.pem', 'other.srl', 'ext', 'srv.key', 'srv.csr', 'srv.pem']) rmSync(join(dir, f), { force: true });
  rmSync(dir, { recursive: true, force: true });
  process.exit();
}
