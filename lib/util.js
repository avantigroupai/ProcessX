'use strict';
const path = require('path');
const { execFile } = require('child_process');

function run(cmd, args, timeout = 5000, env = undefined) {
  return new Promise((resolve) => {
    execFile(cmd, args, { timeout, maxBuffer: 32 * 1024 * 1024, ...(env ? { env } : {}) },
      (err, stdout, stderr) => resolve({
        ok: !err,
        out: stdout || '',
        err: (stderr || (err && err.message) || '').trim(),
      }));
  });
}

function baseName(p) {
  return path.basename(p).replace(/^-/, '');
}

/** Run async work over items with a fixed concurrency pool. */
async function mapPool(items, concurrency, fn) {
  const results = new Array(items.length);
  let i = 0;
  async function worker() {
    while (i < items.length) {
      const idx = i++;
      results[idx] = await fn(items[idx], idx);
    }
  }
  const n = Math.min(concurrency, Math.max(1, items.length));
  await Promise.all(Array.from({ length: n }, () => worker()));
  return results;
}

/** Environment for `ps`: the C locale makes `lstart` a fixed, parseable format. */
const PS_ENV = { ...process.env, LC_ALL: 'C', LANG: 'C' };

/** `lstart` text ("Mon Dec 14 13:48:01 2026") as one canonical string. */
function normLstart(s) {
  return String(s || '').trim().replace(/\s+/g, ' ');
}

function isSameComm(live, expected) {
  if (!live || !expected) return false;
  if (live === expected) return true;
  // `ps -o comm=` returned a filesystem path. Basename equality would treat
  // /usr/bin/git and /opt/homebrew/bin/git as the same process.
  if (live.includes('/')) return false;
  // Short comm (no slash), including a login shell's leading dash.
  return baseName(live) === baseName(expected);
}

/**
 * Same process as a stored record? `comm` alone is not an identity: a pid
 * recycled by the same binary (any other `node`) has the same comm. The start
 * time (`lstart`) is what tells them apart. A record written before 1.2.10 has
 * no lstart and falls back to the comm check.
 */
function isSameIdentity(live, rec) {
  if (!live || !rec) return false;
  if (!isSameComm(live.comm, rec.comm)) return false;
  if (rec.lstart && normLstart(live.lstart) !== normLstart(rec.lstart)) return false;
  return true;
}

module.exports = { run, baseName, mapPool, PS_ENV, normLstart, isSameComm, isSameIdentity };
