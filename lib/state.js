'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');
const { QF_CPU_THRESHOLD, RESTORE_COOLDOWN_MS } = require('./policy');

const SUPPORT_DIR = path.join(os.homedir(), 'Library', 'Application Support', 'ProcessX');
const STATE_FILE = process.env.PROCESSX_STATE || path.join(SUPPORT_DIR, '.processx-state.json');
/** Where versions before 1.2.10 kept state: the repo root. Migrated once. */
const LEGACY_STATE_FILE = path.join(__dirname, '..', '.processx-state.json');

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

/** Read a state file; null when missing or unreadable. Never follows a symlink. */
function readStateFile(file) {
  try {
    if (fs.lstatSync(file).isSymbolicLink()) return null;
    const j = JSON.parse(fs.readFileSync(file, 'utf8'));
    return j && typeof j === 'object' ? j : null;
  } catch {
    return null;
  }
}

function validBg(a) {
  return a && Number.isInteger(a.pid) && a.pid > 0 && typeof a.comm === 'string';
}

/**
 * One-time move of the pre-1.2.10 state file (`<repo>/.processx-state.json`)
 * into the Application Support location. Throttle records from the legacy file
 * are merged in (the new file wins on a pid both hold) so "Restore all" still
 * covers processes an older version slowed down; the legacy config is used only
 * when the new file has none. The legacy file is unlinked only after the merged
 * state is on disk. A symlinked legacy file is left alone.
 * Returns { migrated, records } — records is how many legacy throttles moved.
 */
function migrateLegacyState(legacyFile = LEGACY_STATE_FILE, targetFile = STATE_FILE) {
  if (path.resolve(legacyFile) === path.resolve(targetFile)) return { migrated: false, records: 0 };
  const legacy = readStateFile(legacyFile);
  if (!legacy) return { migrated: false, records: 0 };
  const current = readStateFile(targetFile) || {};
  const merged = new Map();
  let moved = 0;
  for (const a of legacy.bg || []) if (validBg(a)) { merged.set(a.pid, a); moved += 1; }
  for (const a of current.bg || []) if (validBg(a)) merged.set(a.pid, a);
  const out = { bg: [...merged.values()], config: current.config || legacy.config || {} };
  try {
    writeStateFile(targetFile, out);
    fs.unlinkSync(legacyFile);
  } catch (e) {
    console.error('legacy state migration failed:', e.message);
    return { migrated: false, records: 0 };
  }
  return { migrated: true, records: moved };
}

function loadState() {
  // Only the real default location migrates: a PROCESSX_STATE override (the QA
  // harness, a second instance) must never absorb the repo's legacy file.
  if (!process.env.PROCESSX_STATE) {
    const m = migrateLegacyState();
    if (m.migrated) console.log(`migrated ${m.records} throttle record(s) from ${LEGACY_STATE_FILE}`);
  }
  try {
    const j = JSON.parse(fs.readFileSync(STATE_FILE, 'utf8'));
    for (const a of j.bg || []) {
      if (validBg(a)) {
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

/** Atomic, owner-only write of `data` to `file`. Throws on failure. */
function writeStateFile(file, data) {
  ensureStateDir(path.dirname(file));
  const tmp = `${file}.${process.pid}.tmp`;
  try {
    fs.writeFileSync(tmp, JSON.stringify(data, null, 2), { mode: 0o600 });
    fs.chmodSync(tmp, 0o600);
    fs.renameSync(tmp, file);
    const wrote = fs.lstatSync(file);
    if (wrote.isSymbolicLink() || !wrote.isFile()) {
      throw new Error('refusing symlinked state file');
    }
    fs.chmodSync(file, 0o600);
  } catch (e) {
    try { fs.unlinkSync(tmp); } catch { /* ignore */ }
    throw e;
  }
}

function writeStateSync() {
  try {
    writeStateFile(STATE_FILE, { bg: [...bgMap.values()], config });
    dirty = false;
  } catch (e) {
    console.error('state save failed:', e.message);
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
  STATE_FILE, LEGACY_STATE_FILE, bgMap, hotStreak, restoreCooldown, config,
  expireCooldowns, loadState, saveState, flushState, migrateLegacyState,
};
