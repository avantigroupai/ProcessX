'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');
const { QF_CPU_THRESHOLD, RESTORE_COOLDOWN_MS } = require('./policy');

const SUPPORT_DIR = path.join(os.homedir(), 'Library', 'Application Support', 'ProcessX');
const STATE_FILE = process.env.PROCESSX_STATE || path.join(SUPPORT_DIR, '.processx-state.json');

function ensureStateDir(dir) {
  let st = null;
  try { st = fs.lstatSync(dir); } catch { st = null; }
  if (st && st.isSymbolicLink()) {
    throw new Error('refusing symlinked state directory');
  }
  if (!st) fs.mkdirSync(dir, { recursive: true });
  const after = fs.lstatSync(dir);
  if (after.isSymbolicLink() || !after.isDirectory()) {
    throw new Error('refusing symlinked state directory');
  }
  if (path.resolve(dir) === path.resolve(SUPPORT_DIR)) {
    fs.chmodSync(dir, 0o700);
  }
}

// pid -> { pid, comm, name, ts, origin }
const bgMap = new Map();
const hotStreak = new Map();
const restoreCooldown = new Map();
const config = { auto: false, cpuThreshold: QF_CPU_THRESHOLD };

let saveTimer = null;
let dirty = false;

function expireCooldowns(now = Date.now()) {
  for (const [pid, ts] of restoreCooldown) {
    if (now - ts > RESTORE_COOLDOWN_MS) restoreCooldown.delete(pid);
  }
}

function loadState() {
  try {
    const j = JSON.parse(fs.readFileSync(STATE_FILE, 'utf8'));
    for (const a of j.bg || []) {
      if (a && Number.isInteger(a.pid) && a.pid > 0 && typeof a.comm === 'string') {
        bgMap.set(a.pid, a);
      }
    }
    if (j.config) {
      if (typeof j.config.auto === 'boolean') config.auto = j.config.auto;
      if (Number.isFinite(j.config.cpuThreshold) && j.config.cpuThreshold >= 5 && j.config.cpuThreshold <= 100) {
        config.cpuThreshold = j.config.cpuThreshold;
      }
    }
  } catch { /* first run */ }
}

function writeStateSync() {
  try {
    ensureStateDir(path.dirname(STATE_FILE));
    const tmp = STATE_FILE + '.tmp';
    const data = JSON.stringify({ bg: [...bgMap.values()], config }, null, 2);
    fs.writeFileSync(tmp, data, { mode: 0o600 });
    fs.chmodSync(tmp, 0o600);
    fs.renameSync(tmp, STATE_FILE);
    const wrote = fs.lstatSync(STATE_FILE);
    if (wrote.isSymbolicLink() || !wrote.isFile()) {
      throw new Error('refusing symlinked state file');
    }
    fs.chmodSync(STATE_FILE, 0o600);
    dirty = false;
  } catch (e) {
    console.error('state save failed:', e.message);
    try { fs.unlinkSync(STATE_FILE + '.tmp'); } catch { /* ignore */ }
  }
}

/** Debounced atomic state write (coalesces bursts of throttle/restore). */
function saveState(immediate = false) {
  dirty = true;
  if (immediate) {
    if (saveTimer) { clearTimeout(saveTimer); saveTimer = null; }
    writeStateSync();
    return;
  }
  if (saveTimer) return;
  saveTimer = setTimeout(() => {
    saveTimer = null;
    if (dirty) writeStateSync();
  }, 150);
}

function flushState() {
  if (saveTimer) { clearTimeout(saveTimer); saveTimer = null; }
  if (dirty) writeStateSync();
}

module.exports = {
  STATE_FILE, bgMap, hotStreak, restoreCooldown, config,
  expireCooldowns, loadState, saveState, flushState,
};
