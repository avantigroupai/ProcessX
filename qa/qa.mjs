#!/usr/bin/env node
'use strict';
/*
 * ProcessX QA harness — zero-dependency, self-contained.
 *
 *   node qa/qa.mjs            # run every suite against a throwaway server
 *   node qa/qa.mjs --keep     # leave the test server running on exit (debug)
 *   node qa/qa.mjs --only=sec  # run only suites whose id starts with "sec"
 *
 * Spawns its own `node server.js` on a private port with an isolated state
 * file, so it never touches the user's real .processx-state.json or the running
 * dev preview. The end-to-end action test only ever throttles a sacrificial
 * child process this harness spawns itself — never a real user process.
 */

import { spawn, execFile } from 'node:child_process';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import http from 'node:http';
import path from 'node:path';
import fs from 'node:fs';
import os from 'node:os';

const require = createRequire(import.meta.url);
const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, '..');
const SERVER = path.join(ROOT, 'server.js');
const PORT = Number(process.env.QA_PORT || 4788);
const BASE = `http://127.0.0.1:${PORT}`;
const STATE = path.join(os.tmpdir(), `processx-qa-state-${process.pid}.json`);
const ARGS = new Set(process.argv.slice(2));
const KEEP = ARGS.has('--keep');
const ONLY = [...ARGS].find((a) => a.startsWith('--only='))?.slice(7) || '';

// --------------------------------------------------------------- test framework
let passN = 0, failN = 0, skipN = 0;
const failures = [];
let curSuite = '';

function suite(id, name) { curSuite = name; console.log(`\n\x1b[1m▸ ${name}\x1b[0m  \x1b[2m(${id})\x1b[0m`); }
function ok(name, extra = '') {
  passN++; console.log(`  \x1b[32m✓\x1b[0m ${name}${extra ? `  \x1b[2m${extra}\x1b[0m` : ''}`);
}
function bad(name, detail) {
  failN++; failures.push({ suite: curSuite, name, detail });
  console.log(`  \x1b[31m✗ ${name}\x1b[0m`);
  if (detail) console.log(`      \x1b[31m${String(detail).replace(/\n/g, '\n      ')}\x1b[0m`);
}
function skip(name, why) { skipN++; console.log(`  \x1b[33m∼\x1b[0m ${name}  \x1b[2m(skipped: ${why})\x1b[0m`); }
function check(cond, name, detail) { cond ? ok(name) : bad(name, detail); return !!cond; }
function eq(actual, expected, name) {
  const good = actual === expected;
  good ? ok(name, `= ${JSON.stringify(actual)}`) : bad(name, `expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`);
  return good;
}

// ------------------------------------------------------------------- http helper
// Uses raw http so we can send header combinations fetch() forbids (Origin,
// Sec-Fetch-Site, Host, Content-Type on arbitrary requests).
function req(method, urlPath, { headers = {}, body = null, timeout = 8000, noAutoCT = false } = {}) {
  return new Promise((resolve, reject) => {
    const u = new URL(urlPath, BASE);
    const data = body == null ? null : (typeof body === 'string' ? body : JSON.stringify(body));
    const h = { ...headers };
    // Auto-add application/json only when the caller didn't opt out and didn't
    // set a content-type themselves — so the "genuinely no content-type" CSRF
    // case can be exercised faithfully.
    if (data != null && !noAutoCT && !Object.keys(h).some((k) => k.toLowerCase() === 'content-type')) h['Content-Type'] = 'application/json';
    if (data != null) h['Content-Length'] = Buffer.byteLength(data);
    let settled = false;
    const r = http.request({ host: '127.0.0.1', port: PORT, path: u.pathname + u.search, method, headers: h, timeout }, (res) => {
      let buf = '';
      res.on('data', (c) => (buf += c));
      res.on('end', () => {
        settled = true;
        let json = null; try { json = JSON.parse(buf); } catch { /* not json */ }
        resolve({ status: res.statusCode, headers: res.headers, text: buf, json });
      });
    });
    r.on('timeout', () => { r.destroy(new Error('request timeout')); });
    r.on('error', (e) => {
      // The server defends against oversized bodies by destroying the socket,
      // which surfaces client-side as EPIPE/ECONNRESET. That's a valid defense,
      // not a harness failure — resolve with a sentinel so callers can assert it.
      if (!settled && (e.code === 'EPIPE' || e.code === 'ECONNRESET')) {
        settled = true; return resolve({ status: 0, reset: true, headers: {}, text: '', json: null });
      }
      if (!settled) reject(e);
    });
    if (data != null) r.write(data);
    r.end();
  });
}
const sameOrigin = { Origin: BASE, 'Sec-Fetch-Site': 'same-origin', 'Content-Type': 'application/json' };
const run = (cmd, args) => new Promise((res) => execFile(cmd, args, { timeout: 5000 }, (e, o) => res({ ok: !e, out: o || '' })));
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// --------------------------------------------------------------------- lifecycle
let child = null;
function startServer() {
  return new Promise((resolve, reject) => {
    child = spawn('node', [SERVER], {
      cwd: ROOT,
      env: { ...process.env, PORT: String(PORT), PROCESSX_STATE: STATE },
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let out = '';
    const onData = (c) => {
      out += c;
      if (/running at/i.test(out)) { child.stdout.off('data', onData); resolve(); }
    };
    child.stdout.on('data', onData);
    child.stderr.on('data', (c) => { if (process.env.QA_VERBOSE) process.stderr.write(c); });
    child.on('exit', (code) => { if (code && !stopping) reject(new Error(`server exited early (${code})`)); });
    setTimeout(() => reject(new Error('server did not start within 10s')), 10000);
  });
}
let stopping = false;
function stopServer() {
  stopping = true;
  if (child && !KEEP) child.kill('SIGKILL');
  try { fs.unlinkSync(STATE); } catch { /* ignore */ }
}

// ============================================================================ SUITES

async function suiteSmoke() {
  suite('smoke', 'Smoke & API contract');
  const snap = await req('GET', '/api/snapshot');
  check(snap.status === 200 && snap.json, 'GET /api/snapshot returns 200 + JSON', `status ${snap.status}`);
  const s = snap.json || {};
  check(typeof s.ts === 'number', 'snapshot.ts is a number');
  check(typeof s.ncpu === 'number' && s.ncpu > 0, 'snapshot.ncpu > 0', `ncpu=${s.ncpu}`);
  check(s.cpu && typeof s.cpu.totalPct === 'number' && s.cpu.totalPct >= 0 && s.cpu.totalPct <= 100, 'cpu.totalPct in [0,100]', `=${s.cpu?.totalPct}`);
  check(s.mem && s.mem.total > 0 && s.mem.used >= 0 && s.mem.used <= s.mem.total, 'mem.used within [0,total]');
  check(['normal', 'warning', 'critical'].includes(s.mem?.pressure), 'mem.pressure is a known level', `=${s.mem?.pressure}`);
  check(Array.isArray(s.groups) && s.groups.length > 0, 'groups is a non-empty array', `n=${s.groups?.length}`);
  check(Array.isArray(s.slowed), 'slowed is an array');
  check(s.gpu && ('util' in s.gpu), 'gpu.util present (may be null)');
  // Every group has the fields the UI reads.
  const g = (s.groups || [])[0] || {};
  const need = ['key', 'name', 'kind', 'cpu', 'mem', 'count', 'bgCount', 'procs', 'actionable', 'critical', 'system'];
  check(need.every((k) => k in g), 'group has all UI fields', `missing: ${need.filter((k) => !(k in g))}`);
  check(['app', 'cli', 'daemon'].includes(g.kind), 'group.kind is valid', `=${g.kind}`);
  // Config contract
  const cfg = await req('GET', '/api/config');
  check(cfg.status === 200 && typeof cfg.json?.auto === 'boolean' && typeof cfg.json?.cpuThreshold === 'number', 'GET /api/config shape');
  // Cache-Control on API
  check(/no-store|no-cache/.test(snap.headers['cache-control'] || ''), 'API sets Cache-Control no-store/no-cache');
  // Security headers
  check(/nosniff/i.test(snap.headers['x-content-type-options'] || ''), 'X-Content-Type-Options: nosniff');
  check(/no-referrer/i.test(snap.headers['referrer-policy'] || ''), 'Referrer-Policy: no-referrer');
  check(/default-src/i.test(snap.headers['content-security-policy'] || ''), 'Content-Security-Policy present');
  // 404
  const nf = await req('GET', '/api/does-not-exist');
  eq(nf.status, 404, 'unknown path → 404');
  // Static index
  const idx = await req('GET', '/');
  check(idx.status === 200 && /ProcessX/.test(idx.text), 'GET / serves index.html');
  check(/text\/html/.test(idx.headers['content-type'] || ''), 'index served as text/html');
  check(/nosniff/i.test(idx.headers['x-content-type-options'] || ''), 'HTML also has nosniff');
}

async function suiteCsrf() {
  suite('sec-csrf', 'Security — CSRF / cross-site write protection');
  // The matrix: only a request that looks same-origin AND is application/json passes.
  const cases = [
    { name: 'cross-site Sec-Fetch-Site blocked', h: { 'Sec-Fetch-Site': 'cross-site', 'Content-Type': 'application/json' }, blocked: true },
    { name: 'same-site (not same-origin) blocked', h: { 'Sec-Fetch-Site': 'same-site', 'Content-Type': 'application/json' }, blocked: true },
    { name: 'foreign Origin blocked', h: { Origin: 'https://evil.example', 'Content-Type': 'application/json' }, blocked: true },
    { name: 'non-JSON content-type blocked', h: { 'Sec-Fetch-Site': 'same-origin', 'Content-Type': 'text/plain' }, blocked: true },
    { name: 'form content-type blocked (simple-request CSRF)', h: { 'Sec-Fetch-Site': 'same-origin', 'Content-Type': 'application/x-www-form-urlencoded' }, blocked: true },
    { name: 'multipart content-type blocked', h: { 'Sec-Fetch-Site': 'same-origin', 'Content-Type': 'multipart/form-data' }, blocked: true },
    { name: 'no content-type header blocked', h: {}, noAutoCT: true, blocked: true },
    { name: 'malformed Origin blocked', h: { Origin: 'http://', 'Content-Type': 'application/json' }, blocked: true },
    { name: 'same-origin + json allowed', h: sameOrigin, blocked: false },
    { name: "Sec-Fetch-Site 'none' + json allowed", h: { 'Sec-Fetch-Site': 'none', 'Content-Type': 'application/json' }, blocked: false },
    { name: 'loopback Origin + json allowed', h: { Origin: `http://localhost:${PORT}`, 'Content-Type': 'application/json' }, blocked: false },
  ];
  for (const ep of ['/api/quickfast', '/api/deprioritize', '/api/restore', '/api/config']) {
    for (const c of cases) {
      // dry payloads only — never actually throttle anything here
      const body = ep === '/api/quickfast' ? { dry: true } : ep === '/api/config' ? {} : { pids: [] };
      const r = await req('POST', ep, { headers: c.h, body, noAutoCT: !!c.noAutoCT });
      const was = r.status === 403;
      if (was === c.blocked) ok(`${ep}: ${c.name}`, `→ ${r.status}`);
      else bad(`${ep}: ${c.name}`, `expected ${c.blocked ? 'BLOCK(403)' : 'ALLOW'}, got ${r.status}`);
    }
  }
}

async function suiteRebind() {
  suite('sec-rebind', 'Security — DNS rebinding / Host header');
  // A rebound attacker page (evil.com → 127.0.0.1) is same-origin to the browser,
  // so Sec-Fetch-Site:same-origin and no Origin header are sent. The only signal
  // that distinguishes it is the Host header carrying the attacker's domain.
  const attacker = { Host: 'evil.example', 'Sec-Fetch-Site': 'same-origin', 'Content-Type': 'application/json' };
  const rState = await req('POST', '/api/config', { headers: attacker, body: {} });
  check(rState.status === 403, 'POST with foreign Host header blocked (rebinding write)', `got ${rState.status}`);
  // GET /api/snapshot leaks the full process list; a rebound page can read it
  // (same-origin GET sends no Origin). Host validation must gate reads too.
  const rSnap = await req('GET', '/api/snapshot', { headers: { Host: 'evil.example' } });
  check(rSnap.status === 403, 'GET /api/snapshot with foreign Host header blocked (rebinding read)', `got ${rSnap.status}`);
  // Legitimate Host values must still work.
  for (const host of [`127.0.0.1:${PORT}`, `localhost:${PORT}`, `[::1]:${PORT}`]) {
    const r = await req('GET', '/api/snapshot', { headers: { Host: host } });
    check(r.status === 200, `legit Host ${host} allowed`, `got ${r.status}`);
  }
  // Missing Host (HTTP/1.0-style) — server's own poller and curl may omit it; allow.
  const noHost = await req('GET', '/api/snapshot', { headers: {} });
  check(noHost.status === 200, 'request with default Host allowed');
}

async function suiteTraversal() {
  suite('sec-static', 'Security — path traversal & static serving');
  const attacks = [
    '/../server.js', '/../../etc/passwd', '/..%2fserver.js', '/%2e%2e/server.js',
    '/....//server.js', '/public/../server.js', '/../.processx-state.json',
    '/..%5cserver.js', '/%2e%2e%2f%2e%2e%2fetc/passwd', '/./../../server.js',
  ];
  for (const a of attacks) {
    const r = await req('GET', a);
    const leaked = r.status === 200 && /taskpolicy|STATE_FILE|bgMap|module\.exports/.test(r.text);
    if (leaked) bad(`traversal blocked: ${a}`, `LEAKED server source (status ${r.status})`);
    else ok(`traversal blocked: ${a}`, `→ ${r.status}`);
  }
  // A legit nested asset still serves.
  const css = await req('GET', '/style.css');
  check(css.status === 200 && /text\/css/.test(css.headers['content-type'] || ''), 'style.css serves with css mime');
  const js = await req('GET', '/app.js');
  check(js.status === 200 && /javascript/.test(js.headers['content-type'] || ''), 'app.js serves with js mime');
  // Directory should not be served as a file.
  const dir = await req('GET', '/');
  check(dir.status === 200, 'root maps to index (not dir listing)');
}

async function suiteFuzz() {
  suite('fuzz', 'Input validation / fuzzing');
  // Oversized body must be rejected/handled, not OOM.
  const big = 'x'.repeat(2_000_000);
  const r1 = await req('POST', '/api/deprioritize', { headers: sameOrigin, body: `{"junk":"${big}"}` });
  // Either a clean 2xx/4xx, or a defensive socket close (reset) — both mean the
  // 1 MB body cap held and the server did not OOM or hang.
  check(r1.reset || [200, 400, 403, 413].includes(r1.status), 'oversized body capped without crash', `status ${r1.status}${r1.reset ? ' (socket reset)' : ''}`);
  // Malformed JSON → rejected with 400, no crash.
  const r2 = await req('POST', '/api/deprioritize', { headers: sameOrigin, body: '{not json' });
  check(r2.status === 400 && r2.json?.error === 'invalid JSON body', 'malformed JSON → 400 invalid JSON body',
    `status=${r2.status} body=${r2.text}`);
  // Wrong types for pids.
  for (const pids of ['not-an-array', 42, { a: 1 }, [null], ['abc'], [1.5], [-1], [0], [999999999]]) {
    const r = await req('POST', '/api/deprioritize', { headers: sameOrigin, body: { pids } });
    const goodShape = r.status === 200 && Array.isArray(r.json?.applied) && Array.isArray(r.json?.errors);
    check(goodShape, `deprioritize pids=${JSON.stringify(pids)} → safe 200`, `status ${r.status}`);
    // Must never actually apply for these junk inputs.
    if (goodShape && r.json.applied.length) bad(`no throttle for junk pids ${JSON.stringify(pids)}`, `applied ${JSON.stringify(r.json.applied)}`);
  }
  // config bounds
  for (const [val, expect] of [[4, 'reject'], [5, 'accept'], [100, 'accept'], [101, 'reject'], ['50', 'reject'], [NaN, 'reject'], [Infinity, 'reject']]) {
    const r = await req('POST', '/api/config', { headers: sameOrigin, body: { cpuThreshold: val } });
    const applied = r.json?.cpuThreshold === val;
    if (expect === 'accept') check(applied, `cpuThreshold ${JSON.stringify(val)} accepted`);
    else check(!applied, `cpuThreshold ${JSON.stringify(val)} rejected/clamped`, `now ${r.json?.cpuThreshold}`);
  }
  // restore all with nothing slowed → clean empty result
  const ra = await req('POST', '/api/restore', { headers: sameOrigin, body: { all: true } });
  check(ra.status === 200 && Array.isArray(ra.json?.restored), 'restore all (empty) → 200');
  // quickfast dry never mutates
  const before = (await req('GET', '/api/snapshot?f=1')).json.slowed.length;
  await req('POST', '/api/quickfast', { headers: sameOrigin, body: { dry: true } });
  const after = (await req('GET', '/api/snapshot?f=1')).json.slowed.length;
  eq(after, before, 'quickfast dry-run does not change slowed count');
  // PID list is capped (DoS guard) — 250 non-existent pids (> PID_MAX) must not hang or apply
  const flood = Array.from({ length: 250 }, (_, i) => 100_000_000 + i);
  const tFlood = process.hrtime.bigint();
  const rFlood = await req('POST', '/api/deprioritize', { headers: sameOrigin, body: { pids: flood } });
  const floodMs = Number(process.hrtime.bigint() - tFlood) / 1e6;
  check(rFlood.status === 200 && Array.isArray(rFlood.json?.applied), 'oversized pid list returns safe shape');
  check((rFlood.json?.applied || []).length === 0, 'oversized pid list applies nothing');
  check(floodMs < 8000, `oversized pid list handled promptly`, `${floodMs.toFixed(0)}ms`);
  // API errors must not echo raw OS stderr
  const rErr = await req('POST', '/api/deprioritize', { headers: sameOrigin, body: { pids: [1] } });
  const reasons = (rErr.json?.errors || []).map((e) => e.reason || '').join(' ');
  check(!/Usage:|taskpolicy:|Traceback|ENOENT/i.test(reasons), 'client errors are sanitized', reasons);
}

async function suitePerf() {
  suite('perf', 'Performance');
  // Warm the cache.
  await req('GET', '/api/snapshot?f=1');
  // Cached snapshot latency (should be sub-ms served from memory).
  let t = process.hrtime.bigint();
  const N = 40;
  for (let i = 0; i < N; i++) await req('GET', '/api/snapshot');
  let ms = Number(process.hrtime.bigint() - t) / 1e6 / N;
  check(ms < 25, `cached GET /api/snapshot avg < 25ms`, `avg ${ms.toFixed(2)}ms`);
  // Forced sample latency (spawns subprocess fleet) — should still be reasonable.
  t = process.hrtime.bigint();
  const M = 5;
  for (let i = 0; i < M; i++) await req('GET', '/api/snapshot?f=1');
  ms = Number(process.hrtime.bigint() - t) / 1e6 / M;
  check(ms < 1500, `forced sample avg < 1500ms`, `avg ${ms.toFixed(2)}ms`);
  // Concurrency coalescing: 30 forced samples fired at once should not take
  // anywhere near 30× a single sample (they coalesce / floor).
  t = process.hrtime.bigint();
  await Promise.all(Array.from({ length: 30 }, () => req('GET', '/api/snapshot?f=1')));
  const burstMs = Number(process.hrtime.bigint() - t) / 1e6;
  check(burstMs < 3000, '30 concurrent forced samples coalesce (<3s total)', `${burstMs.toFixed(0)}ms`);
  // Payload size sanity.
  const snap = await req('GET', '/api/snapshot');
  check(snap.text.length < 512 * 1024, 'snapshot payload < 512KB', `${(snap.text.length / 1024).toFixed(1)}KB`);
}

async function suiteE2E() {
  suite('e2e', 'End-to-end action (sacrificial process)');
  if (os.platform() !== 'darwin') { skip('throttle/restore round-trip', 'not macOS'); return; }
  const tp = await run('/bin/sh', ['-c', 'command -v taskpolicy || echo none']);
  if (/none/.test(tp.out)) { skip('throttle/restore round-trip', 'taskpolicy unavailable'); return; }

  // Spawn a sacrificial busy child owned by us — this is the ONLY process the
  // harness ever throttles.
  const victim = spawn('node', ['-e', 'const t=Date.now();while(Date.now()-t<60000){Math.sqrt(Math.random())}'], { stdio: 'ignore' });
  const pid = victim.pid;
  try {
    await sleep(700); // let it show up in ps and start burning CPU
    // Slow it down.
    const slow = await req('POST', '/api/deprioritize', { headers: sameOrigin, body: { pids: [pid] } });
    const applied = (slow.json?.applied || []).some((a) => a.pid === pid);
    if (!check(applied, 'sacrificial pid moved to background band', JSON.stringify(slow.json))) { victim.kill('SIGKILL'); return; }
    // Snapshot reflects it as slowed.
    const snap = await req('GET', '/api/snapshot?f=1');
    check((snap.json.slowed || []).some((x) => x.pid === pid), 'snapshot lists it in slowed[]');
    // State file persisted with identity (comm).
    const st = JSON.parse(fs.readFileSync(STATE, 'utf8'));
    check((st.bg || []).some((b) => b.pid === pid && b.comm), 'state file persisted with comm identity');
    const stateMode = fs.statSync(STATE).mode & 0o777;
    check(stateMode === 0o600, 'state file is mode 0600', `mode=0${stateMode.toString(8)}`);
    // Restore it.
    const rest = await req('POST', '/api/restore', { headers: sameOrigin, body: { pids: [pid] } });
    check((rest.json?.restored || []).some((r) => r.pid === pid), 'sacrificial pid restored');
    const snap2 = await req('GET', '/api/snapshot?f=1');
    check(!(snap2.json.slowed || []).some((x) => x.pid === pid), 'snapshot no longer lists it as slowed');
    const st2 = JSON.parse(fs.readFileSync(STATE, 'utf8'));
    check(!(st2.bg || []).some((b) => b.pid === pid), 'state file cleared the record');
    // Server must refuse to throttle itself.
    const selfPid = Number((await run('/bin/sh', ['-c', `lsof -ti tcp:${PORT} -sTCP:LISTEN | head -1`])).out.trim());
    if (selfPid) {
      const self = await req('POST', '/api/deprioritize', { headers: sameOrigin, body: { pids: [selfPid] } });
      const refused = (self.json?.errors || []).some((e) => e.pid === selfPid) && !(self.json?.applied || []).length;
      check(refused, 'server refuses to throttle ProcessX itself', JSON.stringify(self.json));
    } else skip('self-throttle guard', 'could not resolve listener pid');
  } finally {
    // Best-effort cleanup: restore then kill, so we never leave a throttled proc.
    await req('POST', '/api/restore', { headers: sameOrigin, body: { pids: [pid] } }).catch(() => {});
    try { victim.kill('SIGKILL'); } catch { /* already gone */ }
  }
}

async function suiteUnit() {
  suite('unit', 'Unit tests (module import)');
  let mod;
  try { mod = require(SERVER); } catch (e) { bad('require server.js as module', e.message); return; }
  check(typeof mod.buildModel === 'function', 'exports buildModel');
  const { buildModel, groupIsFront, MEDIA_SAFE, actionEligible, cliTitle, procLabel } = mod;

  // MEDIA_SAFE matches real media bundles, not lookalikes.
  const media = [
    ['/Applications/Music.app/Contents/MacOS/Music', true],
    ['/Applications/Spotify.app/Contents/MacOS/Spotify', true],
    ['/Applications/zoom.us.app/Contents/MacOS/aomhost', true],
    ['/Applications/Microsoft Teams.app/Contents/MacOS/Teams', true],
    ['/Users/me/Musicology.app/Contents/MacOS/Musicology', false],
    ['/Users/me/bin/spotifyd-clone', false],
    ['/Applications/VLC.app/Contents/MacOS/VLC', true],
    ['/usr/bin/node', false],
  ];
  for (const [comm, want] of media) {
    eq(MEDIA_SAFE.test(comm), want, `MEDIA_SAFE(${path.basename(comm)})`);
  }

  // actionEligible: media apps skipped only by QuickFast (manual:false), allowed manually.
  const myUid = process.getuid();
  const musicProc = { pid: 12345, comm: '/Applications/Music.app/Contents/MacOS/Music', uid: myUid };
  check(actionEligible(musicProc, { manual: false }) !== null, 'QuickFast skips Music (media-safe)');
  check(actionEligible(musicProc, { manual: true }) === null, 'manual slow of Music allowed');
  const critProc = { pid: 2, comm: 'WindowServer', uid: myUid };
  check(actionEligible(critProc, { manual: true }) !== null, 'WindowServer never eligible (even manual)');
  const otherUser = { pid: 3, comm: '/usr/bin/foo', uid: myUid + 99999 };
  check(actionEligible(otherUser, { manual: true }) !== null, 'other-user process not eligible');

  // buildModel: browser helper tree collapses into the app group (Activity-Monitor style).
  const procs = [
    { pid: 100, ppid: 1, uid: myUid, cpu: 1, rss: 1e8, nice: 0, comm: '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' },
    { pid: 101, ppid: 100, uid: myUid, cpu: 50, rss: 2e8, nice: 0, comm: '/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)' },
    { pid: 102, ppid: 100, uid: myUid, cpu: 5, rss: 1e8, nice: 0, comm: '/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Helper (GPU).app/Contents/MacOS/Google Chrome Helper (GPU)' },
  ];
  const argsMap = new Map([[101, 'Google Chrome Helper (Renderer) --type=renderer']]);
  const model = buildModel(procs, argsMap, null);
  const chrome = model.groups.find((g) => g.name === 'Google Chrome');
  check(chrome && chrome.count === 3, 'Chrome + 2 helpers collapse into one group of 3', `count=${chrome?.count}`);
  check(chrome && Math.abs(chrome.cpu - 56) < 0.001, 'group CPU sums children', `cpu=${chrome?.cpu}`);

  // buildModel: terminal-hosted CLI surfaces as its own row, not buried in Terminal.
  const cliProcs = [
    { pid: 200, ppid: 1, uid: myUid, cpu: 0, rss: 1e7, nice: 0, comm: '/Applications/iTerm.app/Contents/MacOS/iTerm2' },
    { pid: 201, ppid: 200, uid: myUid, cpu: 0, rss: 1e7, nice: 0, comm: '/bin/zsh' },
    { pid: 202, ppid: 201, uid: myUid, cpu: 80, rss: 5e8, nice: 0, comm: 'node' },
  ];
  const cliArgs = new Map([[202, 'node /Users/me/.bin/claude serve']]);
  const cliModel = buildModel(cliProcs, cliArgs, null);
  const cli = cliModel.groups.find((g) => g.kind === 'cli');
  check(cli, 'terminal-hosted CLI becomes its own cli group', cliModel.groups.map((g) => g.name).join(','));
  // parentKey lives on the internal model (allGroups), which groupIsFront reads;
  // it is intentionally not projected into the public groups array.
  const cliInternal = cli && cliModel.allGroups.get(cli.key);
  check(cliInternal && cliInternal.parentKey === 'a:iTerm', 'cli group linked to host terminal via parentKey', `parentKey=${cliInternal?.parentKey}`);
  // Focusing the terminal counts as focusing the CLI.
  const cliModelFront = buildModel(cliProcs, cliArgs, 200);
  const cliKey = cliModelFront.groups.find((g) => g.kind === 'cli')?.key;
  check(groupIsFront(cliKey, cliModelFront), 'groupIsFront: focusing terminal focuses its CLI child');

  // procLabel enriches interpreter rows and tab renderers.
  check(/tab \/ page/.test(procLabel(procs[1], argsMap)), 'renderer labelled as tab/page');
  eq(cliTitle(cliProcs[2], cliArgs), 'node claude', 'cliTitle enriches "node claude"');

  // No self-parenting / infinite loop on a cyclic ppid table (guard test).
  const cyclic = [
    { pid: 300, ppid: 301, uid: myUid, cpu: 1, rss: 1e6, nice: 0, comm: 'a' },
    { pid: 301, ppid: 300, uid: myUid, cpu: 1, rss: 1e6, nice: 0, comm: 'b' },
  ];
  let looped = false;
  try { buildModel(cyclic, new Map(), null); } catch { looped = true; }
  check(!looped, 'buildModel survives a cyclic ppid table');
  check(typeof mod.isSameComm === 'function', 'exports isSameComm');
  eq(mod.isSameComm('/bin/zsh', '-zsh'), false, 'full ps path is not accepted on basename equality alone');
  eq(mod.isSameComm('-zsh', '/bin/zsh'), true, 'short ps comm still matches the expected basename');
  eq(mod.isSameComm('/usr/bin/git', '/opt/homebrew/bin/git'), false, 'different full paths that share a basename do not match');
  eq(mod.isSameComm('/bin/zsh', '/bin/zsh'), true, 'exact full path matches');
  eq(mod.isSameComm('/bin/zsh', '/bin/sh'), false, 'isSameComm rejects a different path');
  eq(mod.isSameComm('', '/bin/sleep'), false, 'empty live comm is rejected');
  const sleeper = spawn('/bin/sleep', ['30']);
  await sleep(200);
  const ps = await run('/bin/ps', ['-p', String(sleeper.pid), '-o', 'comm=']);
  const live = ps.out.trim();
  check(live.length > 0, 'ps returned comm for sacrificial sleep', live);
  if (live.includes('/')) {
    eq(mod.isSameComm(live, '/bin/sleep'), true, 'live full ps path matches /bin/sleep');
    eq(mod.isSameComm(live, '/usr/bin/sleep'), false, 'live full ps path rejects a different binary');
  } else {
    eq(mod.isSameComm(live, '/bin/sleep'), true, 'live short ps comm matches the sleep basename');
  }
  try { sleeper.kill('SIGKILL'); } catch { /* already gone */ }
}

// ---- WCAG contrast, computed straight from the CSS tokens (no browser) -------
// Parses the light :root block and the dark @media override, then checks every
// text-on-tint pair the UI actually renders against AA (4.5 small / 3.0 large).
// This guards the accessibility work in CI without needing a headless browser.
function parseTokens(css) {
  const darkAt = css.indexOf('@media (prefers-color-scheme: dark)');
  const light = css.slice(0, darkAt);
  const dark = css.slice(darkAt);
  const grab = (block) => {
    const t = {};
    for (const m of block.matchAll(/(--[\w-]+):\s*(#[0-9a-fA-F]{6}|rgba?\([^)]+\))/g)) t[m[1]] = m[2];
    return t;
  };
  const lt = grab(light);
  const dk = { ...lt, ...grab(dark) }; // dark overrides light for shared tokens
  return { light: lt, dark: dk };
}
function toRGB(v) {
  if (v.startsWith('#')) return [1, 3, 5].map((i) => parseInt(v.slice(i, i + 2), 16));
  const p = v.match(/[\d.]+/g).map(Number);
  return p.slice(0, 3);
}
function relLum(rgb) {
  const f = rgb.map((v) => { v /= 255; return v <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4; });
  return 0.2126 * f[0] + 0.7152 * f[1] + 0.0722 * f[2];
}
function contrast(fg, bg) { const a = relLum(fg), b = relLum(bg); const hi = Math.max(a, b), lo = Math.min(a, b); return (hi + 0.05) / (lo + 0.05); }
function over(fgHex, alpha, bgRGB) { const f = toRGB(fgHex); return f.map((c, i) => Math.round(c * alpha + bgRGB[i] * (1 - alpha))); }

function suiteContrast() {
  suite('a11y-contrast', 'Accessibility — WCAG AA contrast (from CSS tokens)');
  const css = fs.readFileSync(path.join(ROOT, 'public', 'style.css'), 'utf8');
  const T = parseTokens(css);
  const white = [255, 255, 255];
  for (const theme of ['light', 'dark']) {
    const t = T[theme];
    const bg = toRGB(theme === 'light' ? t['--page'] : t['--surface']);
    const pairs = [
      ['primary button', white, toRGB(t['--btn'])],
      ['button hover', white, toRGB(t['--btn-hover'])],
      ['slowed/background chip', toRGB(t['--accent-strong']), over(t['--accent'], theme === 'light' ? 0.10 : 0.12, bg)],
      ['good chip', toRGB(t['--good-ink']), over(t['--good'], 0.12, bg)],
      ['active chip', toRGB(t['--good-ink']), over(t['--good'], 0.11, bg)],
      ['warning chip', toRGB(t['--warn-ink']), over(t['--warning'], 0.16, bg)],
      ['critical chip', toRGB(t['--crit-ink']), over(t['--critical'], 0.15, bg)],
      ['neutral chip text', toRGB(t['--ink-2']), bg],
      ['muted text', toRGB(t['--muted']), bg],
      ['body ink', toRGB(t['--ink']), bg],
    ];
    for (const [name, fg, b] of pairs) {
      const r = contrast(fg, b);
      if (r >= 4.5) ok(`${theme}: ${name}`, `${r.toFixed(2)}:1`);
      else bad(`${theme}: ${name}`, `${r.toFixed(2)}:1 (< 4.5 AA)`);
    }
  }
}

// ---- Static invariants — guard the responsive & a11y fixes from regressing ---
function suiteStatic() {
  suite('static', 'Static invariants (responsive / a11y / i18n)');
  const css = fs.readFileSync(path.join(ROOT, 'public', 'style.css'), 'utf8');
  const html = fs.readFileSync(path.join(ROOT, 'public', 'index.html'), 'utf8');
  const appjs = fs.readFileSync(path.join(ROOT, 'public', 'app.js'), 'utf8');
  check(/\.controls\s*\{[^}]*flex-wrap:\s*wrap/.test(css), 'controls row wraps (no mobile overflow)');
  check(/overflow:\s*auto/.test(css) || /overflow-x:\s*auto/.test(css), 'process table scrolls inside card');
  check(/\.mobile-meta/.test(css) && /@media\s*\(max-width:\s*720px\)/.test(css), 'mobile process meta layout present');
  check(/:focus-visible\s*\{[^}]*outline:/.test(css), 'keyboard focus-visible ring defined');
  check(/aria-label="Filter apps and processes"/.test(html), 'search input has an accessible label');
  check(/id="offline"[^>]*role="alert"/.test(html), 'offline banner is a live region');
  check(/role="status"/.test(html), 'toast is a status live region');
  check(/prefers-reduced-motion/.test(css), 'reduced-motion styles present');
  check(/data-sort="cpu"/.test(html), 'sortable column headers present');
  check(/id="cpuThreshold"/.test(html), 'CPU threshold control present');
  check(/function setSort|data-sort/.test(appjs), 'front-end supports column sort');
  check(/keydown/.test(appjs), 'keyboard shortcuts wired');
  // The XSS-escaping guard: user-controlled process labels flow through esc().
  check(/function esc\(/.test(appjs) && /innerHTML/.test(appjs), 'front-end escapes dynamic strings (esc)');
  check(/textContent/.test(appjs), 'toast uses textContent (XSS defense in depth)');
  // Swiss-German rule: never the ß character anywhere in shipped text.
  for (const [f, s] of [['style.css', css], ['index.html', html], ['app.js', appjs]]) {
    check(!s.includes('ß'), `${f} contains no ß (Swiss spelling)`);
  }
  // Shared policy file exists and is valid JSON
  const policyPath = path.join(ROOT, 'policy.json');
  check(fs.existsSync(policyPath), 'policy.json present');
  try {
    const pol = JSON.parse(fs.readFileSync(policyPath, 'utf8'));
    check(Array.isArray(pol.critical) && pol.critical.includes('WindowServer'), 'policy.json critical list');
    check(pol.maxPidsPerRequest >= 50, 'policy.json caps pids');
  } catch (e) {
    bad('policy.json parses', e.message);
  }
}

// ------------------------------------------------------------------------- driver
// ---- v1.2.10: pid identity is comm + start time, not comm alone (P2-11) -----
async function restartServer(mutateState) {
  stopping = true;
  await new Promise((res) => { child.once('exit', res); child.kill('SIGTERM'); });
  stopping = false;
  if (mutateState) mutateState();
  await startServer();
}

async function suiteIdentity() {
  suite('ident', 'PID identity: comm + lstart (recycled same-binary pid is never restored)');
  const actions = require(path.join(ROOT, 'lib', 'actions.js'));
  const sample = require(path.join(ROOT, 'lib', 'sample.js'));
  const node = '/opt/homebrew/bin/node';
  check(typeof actions.isSameIdentity === 'function', 'exports isSameIdentity');
  if (typeof actions.isSameIdentity === 'function' && typeof actions.liveIdentity === 'function') {
    eq(actions.isSameIdentity({ comm: node, lstart: 'Mon Dec 14 13:48:02 2026' },
      { comm: node, lstart: 'Mon Dec 14 13:48:01 2026' }), false,
    'same binary, different start time is a different process');
    eq(actions.isSameIdentity({ comm: node, lstart: 'Mon Dec 14 13:48:01 2026' },
      { comm: node, lstart: 'Mon Dec 14  13:48:01 2026' }), true, 'same comm + same lstart matches (whitespace-normalised)');
    eq(actions.isSameIdentity({ comm: '/usr/bin/git', lstart: 'x' }, { comm: '/opt/homebrew/bin/git', lstart: 'x' }), false,
      'different binary never matches');
    eq(actions.isSameIdentity(null, { comm: node }), false, 'missing live process never matches');
    const parsed = sample.parsePsLine('  108     1     0   0.0  1234   0 Sat Dec  5 03:12:57 2026     /usr/libexec/logd');
    check(parsed && parsed.pid === 108 && parsed.lstart === 'Sat Dec 5 03:12:57 2026' && parsed.comm === '/usr/libexec/logd',
      'ps line with lstart parses pid, lstart and comm', JSON.stringify(parsed));
    const neg = sample.parsePsLine('    2     1    -2   0.0   432   0 Sat Dec  5 03:12:57 2026     /usr/sbin/distnoted');
    check(neg && neg.uid === -2 && neg.pid === 2 && neg.comm === '/usr/sbin/distnoted',
      'ps line with a negative ruid parses', JSON.stringify(neg));
  
    const sl = spawn('/bin/sleep', ['30']);
    await sleep(200);
    const live = await actions.liveIdentity(sl.pid);
    check(live && /^\w{3} \w{3} \d{1,2} \d\d:\d\d:\d\d \d{4}$/.test(live.lstart), 'liveIdentity reads a C-locale lstart', JSON.stringify(live));
    if (live) eq(actions.isSameIdentity(live, { comm: live.comm, lstart: live.lstart }), true, 'live process matches its own record');
    try { sl.kill('SIGKILL'); } catch { /* gone */ }
  }

  if (os.platform() !== 'darwin') { skip('recycled-pid restore e2e', 'not macOS'); return; }
  // End to end: throttle a sacrificial child, then rewrite its record's start
  // time — exactly what a recycled pid running the same binary looks like —
  // and ask the server to restore it. It must refuse and drop the record.
  const victim = spawn('node', ['-e', 'setTimeout(()=>{},60000)'], { stdio: 'ignore' });
  const pid = victim.pid;
  const pri = async () => Number((await run('/bin/ps', ['-o', 'pri=', '-p', String(pid)])).out.trim());
  try {
    await sleep(600);
    const slow = await req('POST', '/api/deprioritize', { headers: sameOrigin, body: { pids: [pid] } });
    if (!check((slow.json?.applied || []).some((a) => a.pid === pid), 'sacrificial node throttled', JSON.stringify(slow.json))) return;
    const st = JSON.parse(fs.readFileSync(STATE, 'utf8'));
    const rec = (st.bg || []).find((b) => b.pid === pid);
    check(rec && typeof rec.lstart === 'string' && rec.lstart.length >= 20, 'state record carries lstart', JSON.stringify(rec));
    await restartServer(() => {
      const s2 = JSON.parse(fs.readFileSync(STATE, 'utf8'));
      for (const b of s2.bg || []) if (b.pid === pid) b.lstart = 'Thu Jan  1 00:00:01 2026';
      fs.writeFileSync(STATE, JSON.stringify(s2), { mode: 0o600 });
    });
    const rest = await req('POST', '/api/restore', { headers: sameOrigin, body: { pids: [pid] } });
    check(!(rest.json?.restored || []).some((r) => r.pid === pid), 'restore refuses a same-comm pid whose start time differs',
      JSON.stringify(rest.json));
    check((await pri()) <= 4, 'the process was left in the background band', `pri=${await pri()}`);
    const st3 = JSON.parse(fs.readFileSync(STATE, 'utf8'));
    check(!(st3.bg || []).some((b) => b.pid === pid), 'the mismatched record was dropped');
  } finally {
    await run('/usr/sbin/taskpolicy', ['-B', '-p', String(pid)]);
    try { victim.kill('SIGKILL'); } catch { /* gone */ }
  }
}

// ---- v1.2.10: legacy <repo>/.processx-state.json migrates once (P2-8) -------
async function suiteMigrate() {
  suite('migrate', 'Legacy state file migration');
  const state = require(path.join(ROOT, 'lib', 'state.js'));
  check(typeof state.migrateLegacyState === 'function', 'exports migrateLegacyState');
  if (typeof state.migrateLegacyState !== 'function') return;
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'px-migrate-'));
  try {
    const legacy = path.join(dir, 'legacy.json');
    const target = path.join(dir, 'support', 'state.json');
    fs.writeFileSync(legacy, JSON.stringify({
      bg: [{ pid: 4242, comm: '/bin/sleep', name: 'sleep', ts: 1, origin: 'manual' }, { pid: -1, comm: 'bad' }],
      config: { auto: true, cpuThreshold: 40 },
    }));
    const r1 = state.migrateLegacyState(legacy, target);
    check(r1.migrated && r1.records === 1, 'legacy records migrate (invalid ones dropped)', JSON.stringify(r1));
    const t1 = JSON.parse(fs.readFileSync(target, 'utf8'));
    check(t1.bg.length === 1 && t1.bg[0].pid === 4242, 'migrated throttle record present in the new file');
    check(t1.config.auto === true && t1.config.cpuThreshold === 40, 'legacy config carried over when the new file had none');
    check(!fs.existsSync(legacy), 'legacy file unlinked after the write');
    eq(fs.statSync(target).mode & 0o777, 0o600, 'migrated file is mode 0600');
    eq(state.migrateLegacyState(legacy, target).migrated, false, 'second run is a no-op');

    fs.writeFileSync(legacy, JSON.stringify({ bg: [{ pid: 4242, comm: '/bin/OLD' }, { pid: 5151, comm: '/bin/cat' }],
      config: { auto: false, cpuThreshold: 90 } }));
    state.migrateLegacyState(legacy, target);
    const t2 = JSON.parse(fs.readFileSync(target, 'utf8'));
    const byPid = new Map(t2.bg.map((b) => [b.pid, b]));
    check(byPid.get(4242)?.comm === '/bin/sleep' && byPid.get(5151)?.comm === '/bin/cat',
      'merge keeps the new file on conflicts and adds legacy-only records');
    check(t2.config.cpuThreshold === 40, 'existing config is not overwritten by the legacy one');

    const real = path.join(dir, 'elsewhere.json');
    fs.writeFileSync(real, JSON.stringify({ bg: [{ pid: 7, comm: 'x' }] }));
    fs.symlinkSync(real, legacy);
    eq(state.migrateLegacyState(legacy, target).migrated, false, 'a symlinked legacy file is refused');
    check(fs.lstatSync(legacy).isSymbolicLink(), 'and left in place');
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

// ---- v1.2.14: Linus & Vitalik audit invariants (lock TOCTOU, conservation, abort safety, interactive shells) ----
async function suiteAuditV1214() {
  suite('audit', 'v1.2.14 Kernel/Conservation Audit (TOCTOU, Restore-All cap, aborted QuickFast, lstart norm, shells)');
  const actions = require(path.join(ROOT, 'lib', 'actions.js'));
  const myUid = process.getuid();

  // 1. Interactive session binaries (shells, terminals, terminal helpers) must not be eligible for throttling.
  for (const comm of [
    '/bin/zsh', '-zsh', '/opt/homebrew/bin/tmux',
    '/Applications/iTerm.app/Contents/MacOS/iTerm2',
    '/Applications/Ghostty.app/Contents/MacOS/Ghostty',
    '/Applications/iTerm.app/Contents/MacOS/iTermServer-3.7.7',
    '/Applications/Orca Agents.app/Contents/MacOS/orca-terminal-host',
  ]) {
    check(actions.actionEligible({ pid: 88888, comm, uid: myUid }, { manual: false }) !== null,
      `automatic throttle skips interactive session binary: ${path.basename(comm)}`);
    check(actions.actionEligible({ pid: 88888, comm, uid: myUid }, { manual: true }) !== null,
      `manual throttle refuses interactive session binary: ${path.basename(comm)}`);
  }

  // 2. Malformed or mid-stream aborted POST /api/quickfast must NEVER default dry=false and mutate processes.
  try {
    const badQf = await req('POST', '/api/quickfast', { headers: sameOrigin, body: '{"dry": tru' });
    check(badQf.status === 400 && !badQf.json?.applied,
      'malformed JSON on POST /api/quickfast returns 400 without mutating',
      `status=${badQf.status} body=${badQf.text}`);

    if (os.platform() === 'darwin') {
      const claudeSim = spawn('node', ['-e', '/* claude */ const t=Date.now();while(Date.now()-t<30000){Math.sqrt(Math.random())}'], { stdio: 'ignore' });
      try {
        await sleep(700);
        await new Promise((resolve) => {
          const rawReq = http.request({
            host: '127.0.0.1',
            port: PORT,
            path: '/api/quickfast',
            method: 'POST',
            headers: { ...sameOrigin, 'Content-Length': '12' },
          });
          rawReq.on('error', () => resolve());
          rawReq.write('{"dry":');
          setTimeout(() => { rawReq.destroy(); resolve(); }, 40);
        });
        await sleep(400);
        const snapAfterAbort = await req('GET', '/api/snapshot?f=1');
        check(!(snapAfterAbort.json?.slowed || []).some((s) => s.pid === claudeSim.pid),
          'aborted mid-stream POST /api/quickfast never throttles live processes',
          JSON.stringify(snapAfterAbort.json?.slowed));
      } finally {
        try { claudeSim.kill('SIGKILL'); } catch { /* gone */ }
      }

      // 2b. Blank or non-object JSON bodies are malformed too: must 400, not default dry=false.
      const claudeSim2 = spawn('node', ['-e', '/* claude */ const t=Date.now();while(Date.now()-t<30000){Math.sqrt(Math.random())}'], { stdio: 'ignore' });
      try {
        await req('POST', '/api/config', { headers: sameOrigin, body: { cpuThreshold: 100 } });
        await sleep(900);
        for (const rawBody of ['', '   ', 'null', '[]', '"x"']) {
          const r = await new Promise((resolve, reject) => {
            const rawReq = http.request({
              host: '127.0.0.1',
              port: PORT,
              path: '/api/quickfast',
              method: 'POST',
              headers: { ...sameOrigin, 'Content-Length': String(Buffer.byteLength(rawBody)) },
            }, (res) => {
              let b = '';
              res.on('data', (c) => (b += c));
              res.on('end', () => resolve({ status: res.statusCode, text: b }));
            });
            rawReq.on('error', reject);
            if (rawBody) rawReq.write(rawBody);
            rawReq.end();
          });
          check(r.status === 400 && !/"applied":\[\{/.test(r.text),
            `blank/non-object body ${JSON.stringify(rawBody)} on /api/quickfast returns 400 without mutating`,
            `status=${r.status} body=${r.text}`);
        }
        const snapAfterBad = await req('GET', '/api/snapshot?f=1');
        check(!(snapAfterBad.json?.slowed || []).some((s) => s.pid === claudeSim2.pid),
          'blank/non-object bodies never throttle the sacrificial process',
          JSON.stringify(snapAfterBad.json?.slowed));
      } finally {
        await req('POST', '/api/restore', { headers: sameOrigin, body: { all: true } }).catch(() => {});
        try { claudeSim2.kill('SIGKILL'); } catch { /* gone */ }
      }
    }

    // 2c. Sibling non-quickfast POST endpoints (/api/config, /api/deprioritize, /api/restore)
    // must reject blank, whitespace, null, array, primitive, and malformed JSON bodies with 400
    // and perform zero disk/config/process state mutations; valid objects must not coerce truthy
    // non-booleans (e.g. {"all":"false"}) or non-string group keys (e.g. {"group":["a:..."]}).
    await req('POST', '/api/config', { headers: sameOrigin, body: { auto: false, cpuThreshold: 37 } });
    try { fs.unlinkSync(STATE); } catch { /* absent */ }
    const badJsonBodies = [
      ['no-body', null],
      ['blank', ''],
      ['spaces', '   '],
      ['whitespace', '\n\t '],
      ['null', 'null'],
      ['empty-array', '[]'],
      ['pid-array', '[1]'],
      ['bool-true', 'true'],
      ['bool-false', 'false'],
      ['number', '42'],
      ['string', '"all"'],
      ['malformed', '{"auto":'],
    ];
    for (const ep of ['/api/config', '/api/deprioritize', '/api/restore']) {
      for (const [label, rawBody] of badJsonBodies) {
        const r = await req('POST', ep, { headers: sameOrigin, body: rawBody });
        check(r.status === 400 && r.json?.error === 'invalid JSON body',
          `${ep} rejects ${label} body (${JSON.stringify(rawBody)}) with 400`,
          `status=${r.status} body=${r.text}`);
      }
    }
    check(!fs.existsSync(STATE),
      'non-quickfast POST endpoints write zero disk state on blank/null/array/primitive/malformed JSON');
    const cfgAfterBad = await req('GET', '/api/config');
    check(cfgAfterBad.json?.auto === false && cfgAfterBad.json?.cpuThreshold === 37,
      'config unchanged after blank/null/array/primitive/malformed POSTs',
      JSON.stringify(cfgAfterBad.json));

    // Valid no-op objects must also avoid gratuitous disk writes when nothing changes.
    await req('POST', '/api/config', { headers: sameOrigin, body: {} });
    await req('POST', '/api/config', { headers: sameOrigin, body: { cpuThreshold: 4 } });
    await req('POST', '/api/restore', { headers: sameOrigin, body: {} });
    await req('POST', '/api/restore', { headers: sameOrigin, body: { pids: [] } });
    await req('POST', '/api/deprioritize', { headers: sameOrigin, body: {} });
    check(!fs.existsSync(STATE),
      'no-op valid object POSTs on /api/config, /api/restore, /api/deprioritize do not rewrite STATE');
    await req('POST', '/api/config', { headers: sameOrigin, body: { cpuThreshold: 25 } });

    if (os.platform() === 'darwin') {
      const tmpBin = path.join(os.tmpdir(), `px-qa-sleep-${process.pid}`);
      try { fs.unlinkSync(tmpBin); } catch { /* absent */ }
      fs.symlinkSync('/bin/sleep', tmpBin);
      const detachedOut = (await run('/bin/sh', ['-c', `"${tmpBin}" 60 </dev/null >/dev/null 2>&1 & echo $!`])).out.trim();
      const sPid = Number(detachedOut);
      try {
        await sleep(500);
        const snapPre = await req('GET', '/api/snapshot?f=1');
        const victimGroup = `d:px-qa-sleep-${process.pid}`;
        check(sPid > 0 && (snapPre.json?.groups || []).some((g) => g.key === victimGroup),
          'isolated sacrificial daemon group present', `${victimGroup} pid=${sPid}`);
        const rSlow = await req('POST', '/api/deprioritize', { headers: sameOrigin, body: { pids: [sPid] } });
        if (check((rSlow.json?.applied || []).some((a) => a.pid === sPid), 'sibling contract sacrificial pid slowed')) {
          for (const trap of [
            { all: 'false' },
            { all: 1 },
            { all: [] },
            { group: [victimGroup] },
            { group: true },
          ]) {
            const rTrap = await req('POST', '/api/restore', { headers: sameOrigin, body: trap });
            check(rTrap.status === 200 && (rTrap.json?.restored || []).length === 0,
              `/api/restore ignores non-boolean/non-string coercion payload ${JSON.stringify(trap)}`,
              JSON.stringify(rTrap.json));
          }
          const snapMid = await req('GET', '/api/snapshot?f=1');
          check((snapMid.json?.slowed || []).some((s) => s.pid === sPid),
            'sacrificial pid stays slowed after /api/restore coercion payloads',
            JSON.stringify(snapMid.json?.slowed));

          await req('POST', '/api/restore', { headers: sameOrigin, body: { pids: [sPid] } });
          for (const trap of [
            { group: [victimGroup] },
            { group: true },
            { group: 123 },
          ]) {
            const rTrap = await req('POST', '/api/deprioritize', { headers: sameOrigin, body: trap });
            check(rTrap.status === 200 && (rTrap.json?.applied || []).length === 0,
              `/api/deprioritize ignores non-string group coercion payload ${JSON.stringify(trap)}`,
              JSON.stringify(rTrap.json));
            if ((rTrap.json?.applied || []).length) {
              await req('POST', '/api/restore', { headers: sameOrigin, body: { group: victimGroup } }).catch(() => {});
            }
          }
        }
      } finally {
        if (sPid > 0) {
          await run('/usr/sbin/taskpolicy', ['-B', '-p', String(sPid)]);
          try { process.kill(sPid, 'SIGKILL'); } catch { /* gone */ }
        }
        try { fs.unlinkSync(tmpBin); } catch { /* gone */ }
      }
    }
  } finally {
    // Clean up in case a broken server mutated real processes during RED testing
    for (let i = 0; i < 3; i++) {
      const r = await req('POST', '/api/restore', { headers: sameOrigin, body: { all: true } }).catch(() => null);
      if (!r?.json?.restored?.length) break;
    }
  }

  // 3. Pipelined deprioritize -> restore({ all: true }) lock-boundary TOCTOU:
  // restore({ all: true }) queued after deprioritize must snapshot bgMap INSIDE withActionLock, not before.
  if (os.platform() === 'darwin') {
    const victim = spawn('node', ['-e', 'setTimeout(()=>{},60000)'], { stdio: 'ignore' });
    const pid = victim.pid;
    try {
      await sleep(600);
      // Warm snapshot cache disabled via ?f=1 wait so deprioritize spends ~100ms in getSnapshot/liveIdentity
      await sleep(400);
      const pSlow = req('POST', '/api/deprioritize', { headers: sameOrigin, body: { pids: [pid] } });
      await sleep(15);
      const pRestoreAll = req('POST', '/api/restore', { headers: sameOrigin, body: { all: true } });
      const [rSlow, rRest] = await Promise.all([pSlow, pRestoreAll]);
      check((rSlow.json?.applied || []).some((a) => a.pid === pid), 'pipelined slow applied first', JSON.stringify(rSlow.json));
      check((rRest.json?.restored || []).some((a) => a.pid === pid),
        'pipelined restore({all:true}) sees pid added by preceding in-flight deprioritize',
        JSON.stringify(rRest.json));
      const snap = await req('GET', '/api/snapshot?f=1');
      check(!(snap.json?.slowed || []).some((s) => s.pid === pid),
        'no process left stranded in slowed[] after pipelined restore({all:true})');
    } finally {
      await run('/usr/sbin/taskpolicy', ['-B', '-p', String(pid)]);
      try { victim.kill('SIGKILL'); } catch { /* gone */ }
    }
  }

  // 4. Conservation: whitespace-padded lstart in persisted state must NOT drop live throttled pid on snapshot/restore.
  if (os.platform() === 'darwin') {
    const victim = spawn('node', ['-e', 'setTimeout(()=>{},60000)'], { stdio: 'ignore' });
    const pid = victim.pid;
    try {
      await sleep(600);
      const slow = await req('POST', '/api/deprioritize', { headers: sameOrigin, body: { pids: [pid] } });
      if (check((slow.json?.applied || []).some((a) => a.pid === pid), 'conservation victim throttled')) {
        await restartServer(() => {
          const st = JSON.parse(fs.readFileSync(STATE, 'utf8'));
          for (const b of st.bg || []) {
            if (b.pid === pid && b.lstart) {
              // Double-space before day/time, as raw C-locale ctime/ps emits for single-digit days
              b.lstart = b.lstart.replace(' ', '  ');
            }
          }
          fs.writeFileSync(STATE, JSON.stringify(st), { mode: 0o600 });
        });
        const snap = await req('GET', '/api/snapshot?f=1');
        check((snap.json?.slowed || []).some((s) => s.pid === pid),
          'snapshot retains throttled process when persisted lstart has extra whitespace',
          JSON.stringify(snap.json?.slowed));
        const rest = await req('POST', '/api/restore', { headers: sameOrigin, body: { pids: [pid] } });
        check((rest.json?.restored || []).some((r) => r.pid === pid),
          'restore succeeds when persisted lstart has extra whitespace',
          JSON.stringify(rest.json));
      }
    } finally {
      await run('/usr/sbin/taskpolicy', ['-B', '-p', String(pid)]);
      try { victim.kill('SIGKILL'); } catch { /* gone */ }
    }
  }

  // 5. Conservation: restore({ all: true }) must drain all > MAX_PIDS (200) live entries in bgMap rather than truncating at 200.
  if (os.platform() === 'darwin') {
    const sleepers = Array.from({ length: 204 }, () => spawn('/bin/sleep', ['25'], { stdio: 'ignore' }));
    try {
      await sleep(300);
      const psAll = await run('/bin/ps', ['-axwwo', 'pid=,lstart=,comm='],);
      const byPid = new Map();
      for (const line of psAll.out.split('\n')) {
        const m = line.trim().match(/^(\d+)\s+(\w{3}\s+\w{3}\s+\d{1,2}\s+\d\d:\d\d:\d\d\s+\d{4})\s+(.+)$/);
        if (m) byPid.set(+m[1], { lstart: m[2].replace(/\s+/g, ' '), comm: m[3].trim() });
      }
      const liveBg = sleepers
        .map((s) => ({ pid: s.pid, meta: byPid.get(s.pid) }))
        .filter((x) => x.pid && x.meta)
        .map((x) => ({
          pid: x.pid,
          comm: x.meta.comm,
          lstart: x.meta.lstart,
          name: 'sleep',
          ts: Date.now(),
          origin: 'quickfast',
        }));
      check(liveBg.length > 200, 'spawned >200 live sacrificial sleepers for MAX_PIDS conservation check', `n=${liveBg.length}`);
      await restartServer(() => {
        fs.writeFileSync(STATE, JSON.stringify({ bg: liveBg, config: { auto: false, cpuThreshold: 25 } }), { mode: 0o600 });
      });
      const rRestAll = await req('POST', '/api/restore', { headers: sameOrigin, body: { all: true }, timeout: 20000 });
      check(rRestAll.status === 200 && !rRestAll.reset,
        'restore({all:true}) across >200 processes completes 200 without readBody timeout reset',
        `status=${rRestAll.status} reset=${!!rRestAll.reset}`);
      const afterAll = JSON.parse(fs.readFileSync(STATE, 'utf8'));
      eq((afterAll.bg || []).length, 0, 'restore({all:true}) clears all >200 live records without MAX_PIDS=200 truncation');
    } finally {
      for (const s of sleepers) { try { s.kill('SIGKILL'); } catch { /* gone */ } }
    }
  }
}

const SUITES = [
  ['smoke', suiteSmoke], ['sec-csrf', suiteCsrf], ['sec-rebind', suiteRebind],
  ['sec-static', suiteTraversal], ['fuzz', suiteFuzz], ['perf', suitePerf],
  ['e2e', suiteE2E], ['ident', suiteIdentity], ['migrate', suiteMigrate],
  ['unit', suiteUnit], ['audit', suiteAuditV1214], ['a11y-contrast', suiteContrast],
  ['static', suiteStatic],
];

(async () => {
  console.log(`\x1b[1mProcessX QA\x1b[0m  port=${PORT}  state=${path.basename(STATE)}`);
  try {
    await startServer();
  } catch (e) {
    console.error(`\x1b[31mCould not start server: ${e.message}\x1b[0m`);
    process.exit(2);
  }
  const t0 = Date.now();
  try {
    for (const [id, fn] of SUITES) {
      if (ONLY && !id.startsWith(ONLY)) continue;
      await fn();
    }
  } catch (e) {
    bad('harness crashed', e.stack || e.message);
  }
  const secs = ((Date.now() - t0) / 1000).toFixed(1);
  console.log(`\n\x1b[1m── Summary ──\x1b[0m  ${secs}s`);
  console.log(`  \x1b[32m${passN} passed\x1b[0m   ${failN ? `\x1b[31m${failN} failed\x1b[0m` : '0 failed'}   ${skipN} skipped`);
  if (failures.length) {
    console.log('\n\x1b[31mFailures:\x1b[0m');
    for (const f of failures) console.log(`  • [${f.suite}] ${f.name}${f.detail ? ` — ${f.detail}` : ''}`);
  }
  stopServer();
  process.exit(failN ? 1 : 0);
})();

process.on('SIGINT', () => { stopServer(); process.exit(130); });
process.on('exit', stopServer);
