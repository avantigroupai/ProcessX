# ProcessX

A macOS process & priority monitor with one-click reversible `PRIO_DARWIN_BG` throttling, Swap-vs-APFS headroom diagnostics, and build-guarded Emergency Cleanup.

![ProcessX](https://img.shields.io/badge/macOS-taskpolicy-blue) [![Homebrew](https://img.shields.io/badge/brew-avantigroupai%2Ftap%2Fprocessx-FBB040)](https://github.com/avantigroupai/homebrew-tap)

![ProcessX v1.2.6 silent demo: 1-click PRIO_DARWIN_BG Slow down, Disk/Swap Diagnostics, and Emergency Disk Cleanup](assets/processx-demo.gif)

**Website:** <https://avantigroupai.github.io/processx-web/> ·
**Essay:** [Why `PRIO_DARWIN_BG` beats `renice`](https://avantigroupai.github.io/processx-web/why-prio-darwin-bg/) ·
**Native menu-bar app:** [`swift/`](swift/) ·
**QA log:** [`qa/ITERATIONS.md`](qa/ITERATIONS.md)

Two builds share one policy engine: a native Swift menu-bar app (zero
subprocesses, reads the kernel directly) and the zero-dependency Node web app
documented below.

## Install

### 1. Homebrew (Recommended)

```sh
brew install --cask avantigroupai/tap/processx
```

### 2. Direct Notarized `.dmg` (macOS 26+, Apple Silicon & Intel)

Download [`ProcessX-1.2.13-universal.dmg`](https://github.com/avantigroupai/ProcessX/releases/download/v1.2.13/ProcessX-1.2.13-universal.dmg) from [GitHub Releases](https://github.com/avantigroupai/ProcessX/releases/tag/v1.2.13) and drag `ProcessX.app` to `/Applications`.

## Why no other macOS tool can do a CPU cap like ProcessX

Running parallel **Claude Code**, **Codex**, **Cargo**, and **Playwright** jobs turns modern MacBooks into jet engines — and when free APFS SSD headroom drops, macOS swapfile expansion trashes SLC write cache and stalls the foreground UI.

1. **Reversible `PRIO_DARWIN_BG` (`taskpolicy -b` / `setpriority(PRIO_DARWIN_PROCESS, pid, PRIO_DARWIN_BG)`):** Unlike unprivileged `renice` — a one-way door you can raise without `root` but can never lower back — `PRIO_DARWIN_BG` sets XNU's external background policy (`TASK_POLICY_EXTERNAL`), which is **reversible without `sudo`** for processes you own (without disturbing a process's own `TASK_POLICY_INTERNAL` state). It lowers CPU QoS/priority, nudges `sched_amp` toward efficiency cores (spilling to P-cores if E-cores saturate or importance boosts apply), sets utility-tier disk I/O under contention, and coalesces newly armed timers.
2. **4-Layer Crash-Safe Hard CPU Cap:** Duty-cycled `SIGSTOP`/`SIGCONT` over 200 ms windows. (1) PID + kernel start-time persistence (`caps.json`) is written *before* the first `SIGSTOP`, and a cap whose record can't be written is refused rather than applied. (2) An async-signal-safe C `sigaction` resume table (lock-free, single-writer, on an alternate signal stack) resumes on catchable fatal signals: `SIGSEGV`, `SIGBUS`, `SIGILL`, `SIGFPE`, `SIGABRT`, `SIGTRAP` (Swift runtime traps), `SIGSYS`, `SIGEMT`, `SIGXCPU`, `SIGXFSZ`, `SIGPIPE`, `SIGTERM`, `SIGHUP`, `SIGINT`, `SIGQUIT`, and stack overflow. (3) A detached `kqueue` guardian (`Contents/Helpers/processx-capguard`) waits on `EVFILT_PROC` (`NOTE_EXIT`). It has its own executable name, so `killall -9 ProcessX` / `pkill -9 ProcessX` don't take it down with the app. (4) On the next launch, ProcessX resumes anything a previous run left stopped. Every layer resumes only pids ProcessX itself stopped that are still in the `SSTOP` state, so a process you `^Z`'d or another tool paused is left alone.
3. **Swap-vs-APFS Headroom & Emergency Cleanup:** ProcessX pairs priority control with live Swap-vs-SSD headroom diagnostics and a **build-guarded Emergency Cleanup** sheet that safely reclaims gigabytes of idle Cargo, npm/pnpm/Yarn/Bun, and Xcode `DerivedData` caches while **never touching source repos or AI session histories** (`.claude`, `.codex`, `.grok`, `orca`).
4. **Ecosystem integrations:** Launch **[DiskX](https://avantigroupai.github.io/diskx-web/)** ([GitHub](https://github.com/avantigroupai/DiskX)) for deep APFS/snapshot treemaps or **[ASYS](https://avantihtml.avantigroupai.workers.dev/reports/asys/)** ([GitHub](https://github.com/avantigroupai/asys-releases)) for full system diagnostics directly from the Disk & Swap inspector.

## Run the local web app from source

```sh
node server.js          # -> http://localhost:4747
# or
npm start
npm test                # QA harness (CSRF, rebinding, fuzz, e2e, a11y)
```

No npm dependencies, no admin rights, nothing to install.

Policy constants (critical processes, media-safe list, QuickFast patterns, PID
caps) live in `policy.json` and are loaded by the Node server under `lib/`.

## What it does

- **Live monitor** — CPU, GPU (device utilization, plus a per-process GPU column
  in the native app), memory + memory-pressure and swap, sampled every 2 s.
  In the native app, clicking the CPU, GPU or Memory card sorts the table by
  it, clicking *Slowed down* filters to throttled or capped apps, and the
  columns can be dragged wider or narrower and scale with the window. Processes are grouped per app the way Activity
  Monitor does it (Chrome + its 100 helpers = one row), and terminal-hosted CLI
  sessions (e.g. a `claude` Code session) surface as their own top-level rows
  instead of hiding inside "Terminal".
- **Browser tabs** — expanding a browser row lists its renderer processes
  ("tab / page"), so one heavy tab can be slowed without touching the browser.
  Helpers launched with `--extension-process` are labelled "extension" instead:
  they are renderers, but they serve no tab (13 of 36 on one Chrome).
  (macOS does not expose tab *titles* per renderer without a debugging port, so
  rows are identified by renderer PID.)
- **One-click "Slow down"** — moves a process (or a whole app group) into
  macOS's background resource band via `taskpolicy -b -p PID`. The scheduler
  throttles its CPU, disk I/O and timers. **Fully reversible** with "Restore"
  (`taskpolicy -B`) — which is why ProcessX uses taskpolicy instead of `renice`
  (a nice value can never be lowered back without root).
- **QuickFast** — one click to make the system snappy: pushes background hogs
  into the low-priority band. Targets processes matching *claude / cowork /
  anthropic* (Claude Desktop, Claude Code, Cowork sessions) plus anything else
  using ≥ 25 % of a core in the background. It never touches:
  - the frontmost app (what you're actively using),
  - protected system processes (WindowServer, Finder, coreaudiod, …),
  - media / call apps (Music, Spotify, Zoom, Teams, FaceTime, …),
  - processes owned by other users,
  - ProcessX itself.
  Everything QuickFast does is listed in a toast and undone by **Restore all**.
- **Auto-tame (watchdog)** — optional setting ("Auto-tame background hogs").
  When ON, any *background* process that stays above the CPU threshold for
  ~8 s (3 consecutive ticks) is moved to the background band automatically —
  the classic case being an `ffmpeg` encode that XNU's `sched_amp` recommends for
  efficiency cores (spilling to P-cores only if E-cores saturate) instead of starving the UI. Bringing an auto-tamed app to
  the foreground restores it instantly (focus rescue), and a manually restored
  process gets a 10-minute cooldown so the watchdog never fights you. The same
  protected/media/foreground exclusions as QuickFast apply.
- **Slow-hog alerts (native app only, on by default)** — the interactive
  counterpart to Auto-tame: instead of quietly reprioritizing a hog, ProcessX
  asks. When a background app group stays above the CPU threshold for the same
  ~8 s streak Auto-tame uses, it sends a macOS notification naming the app, with
  **Slow Down** and **Cap** action buttons and the tradeoff spelled out right in
  the notification body — Slow Down is the gentler, always-reversible priority
  change; Cap is the stronger hard ceiling that works by suspending and
  resuming the app, which can stutter a live connection while paused. Either
  button acts immediately, no window or popover needs to be open. A group
  Auto-tame already grabbed silently never reaches this (no double-handling),
  and answering — or ignoring — an alert starts a 10-minute cooldown before the
  same group can alert again. Turn it off with "Notify on hogs" in the window's
  controls bar or the menu-bar popover.
- **Hard CPU cap (native app only, opt-in)** — set from the speedometer menu on
  an app row: "Cap at 25% of a core" holds that app's whole process group under the
  number. This is the one action that *suspends*: macOS exposes no per-process
  CPU quota (`RLIMIT_CPU_USAGE_MONITOR` reports a breach, it can't hold a process
  under one), so a cap is duty-cycled `SIGSTOP`/`SIGCONT` with a closed loop that
  measures the group's real CPU each 200 ms period and adjusts the run window.
  Because a suspended app can't respond, it's gated harder than everything else:
  never the foreground app, never system, media or call apps, never terminals or
  shells, never a job your shell is managing (a hard stop would make zsh/bash
  report it as suspended and hand it to `fg`/`bg`; use Slow Down for those),
  never a process the kernel says has a controlling terminal (a background job
  and a job whose stdout was redirected still have one; suspending it can
  interrupt the shell and terminal input — that Cap control is grey and
  disabled, with the reason beside it; Slow Down stays available when it is
  safe, and Uncap stays available; a process that has dropped its controlling
  terminal can still be capped),
  never a process something else already suspended, paused instantly
  when you bring the app to the front (and back on once it leaves), and shown
  behind a one-time explainer.
  Crash safety has four layers:
  - The pid list is written to disk *before* the first `SIGSTOP`. If the write
    fails, the cap is refused.
  - A signal handler on an alternate stack resumes everything on any catchable
    fatal signal, including Swift runtime traps (`SIGTRAP`) and stack overflow.
  - A detached guardian process (`Contents/Helpers/processx-capguard`) waits on
    the app's exit via `kqueue` and resumes for it after a `SIGKILL`. Because it
    has its own executable name, `killall -9 ProcessX` doesn't kill it too.
  - At the next launch, ProcessX releases anything a previous run left stopped.

  Recovery only `SIGCONT`s pids ProcessX itself stopped that are still stopped,
  never a process you suspended on purpose. Deliberately not
  in the Node build: an HTTP endpoint that can freeze applications is a worse idea
  than a menu item.
- **Quit / Force Quit (native app only)** — the power menu on a row, for when
  slowing something down isn't the answer. **Quit** asks: for an app that's
  `NSRunningApplication.terminate()`, the same request the Dock's Quit sends, so
  the app runs its own shutdown and can put a save prompt on screen (a bare
  `SIGTERM` would not — a Cocoa app has no handler for it, so "Quit" would just
  be Force Quit with a nicer label). Non-app processes get `SIGTERM`. **Force
  Quit** doesn't ask: `SIGKILL` to every process in the group, unsaved work
  included. Both confirm in an alert, and Return is unbound on the destructive
  one. A suspended process is resumed first (it can't answer a quit request while
  it isn't running) and a capped group has its cap released before being asked;
  because a request isn't an outcome, the status line checks back and says so if
  the app is still there. Refused for ProcessX itself, anything ProcessX is
  running inside, protected system processes and other users' work — but *not*
  for media/call apps, since the reason QuickFast skips those (it acts on its
  own) doesn't apply to a button you pressed. Deliberately not in the Node build,
  for the same reason as the cap: an HTTP endpoint that can kill applications is
  a worse idea than a menu item.
- **Persistence** — applied throttles are recorded in `~/Library/Application Support/ProcessX/.processx-state.json` (mode `0600`)
  (with the process's command name and start time, so a reused PID is never
  mis-restored) and survive a server restart. Records for exited processes are
  pruned automatically. A state file left by pre-1.2.9 builds next to the
  checkout (`.processx-state.json`) is migrated on first start so its throttled
  processes can still be restored.

## API

| Endpoint | Body | Effect |
|---|---|---|
| `GET /api/snapshot` | — | full system snapshot (`?f=1` forces a fresh sample) |
| `POST /api/quickfast` | `{ "dry": true? }` | apply (or preview) QuickFast |
| `POST /api/deprioritize` | `{ "pids": [..] }` or `{ "group": "a:Google Chrome" }` | background band |
| `POST /api/restore` | `{ "pids": [..] }`, `{ "group": .. }` or `{ "all": true }` | lift back out |
| `GET/POST /api/config` | `{ "auto": bool, "cpuThreshold": 5..100 }` | read / change settings |

## Security model

The server binds `127.0.0.1` only, but loopback is still reachable from any page
in your browser — so every state-changing `POST` is gated by an Origin /
`Sec-Fetch-Site` / `application/json` check (`crossSite()` in `lib/http.js`). That
blocks the CSRF vector where a malicious site silently throttles your processes.
Every `/api/*` route (reads included) also validates the `Host` header
(`badHost()`): a DNS-rebinding page — one that repoints its own domain at
`127.0.0.1` so the browser treats it as same-origin, defeating the Origin /
`Sec-Fetch-Site` check — still carries its own domain in `Host`, so it is
rejected before it can read your process list or issue an action. Forced samples
(`?f=1`) are rate-floored so a hostile loop can't burn CPU sampling. Mutating
POSTs are token-bucket rate-limited, PID lists are capped and sanitized, and
responses never echo raw OS stderr. Static responses send CSP, `nosniff`, and
`Referrer-Policy`. There is deliberately **no authentication**: ProcessX can only
affect processes you already own, which any local process running as you could
do by calling `taskpolicy` directly.

## Known limitations

- **PID reuse (TOCTOU):** between sampling and the `taskpolicy` call there is a
  millisecond-wide window where a PID could die and be recycled. Persisted
  records are identity-checked (stored `comm` + start time vs live) on every sample,
  so a stale record is dropped rather than acted on — but the throttle itself is
  not transactional. In practice this requires PID wraparound inside that
  window.
- **Per-process GPU is native-app only.** The Swift app reads each process's
  accumulated GPU time from IOKit (`AGXDeviceUserClient`), no admin rights
  needed; the web build still shows device-wide GPU utilization only.
- **A cap's ~2 % floor is nominal (4 ms / 200 ms).** Every
  capped group keeps a 4 ms sliver of each 200 ms duty cycle so it is never frozen outright,
  which puts a nominal ~2 % floor under how low a cap can go (actual achieved CPU can sit higher under scheduler/timer jitter). A capped app is also genuinely
  unresponsive while `SIGSTOP`ed — userspace/XPC locks held across a stop slice stall waiters, sockets can time out, and timers drift — which is
  inherent to `SIGSTOP`/`SIGCONT`, not a bug in this implementation.
- **Browser tabs are identified by renderer PID**, not page title — reading tab
  titles would require attaching to each browser's debug port.
- **A renderer outside the background band is not necessarily on screen.**
  Browsers park hidden tabs themselves, but lazily: on one Chrome, 14 page
  renderers sat above the background band against 4 tabs actually on screen. The
  band tells you a renderer is not parked, nothing more.

## Tuning

QuickFast's name patterns and CPU threshold are constants at the top of
`server.js` (`QF_PATTERNS`, `QF_CPU_THRESHOLD`), as are the protected-process
(`CRITICAL`) and media-safe (`MEDIA_SAFE`) lists.

## QA

```sh
node qa/qa.mjs            # full suite (spawns an isolated throwaway server)
node qa/qa.mjs --only=sec # only the security suites
```

A zero-dependency harness ([`qa/qa.mjs`](qa/qa.mjs)) that spins up its own server
on a private port with an isolated state file (never touching your real
`.processx-state.json`) and runs 215 checks across these areas:

- **API contract** — snapshot / config shape, cache headers, 404s, static serving.
- **CSRF** — the full `Sec-Fetch-Site` / `Origin` / `Content-Type` matrix across
  every state-changing endpoint.
- **DNS rebinding** — foreign `Host` rejected on reads and writes; loopback allowed.
- **Path traversal** — encoded/`..`/backslash payloads can't escape `public/`.
- **Fuzzing** — junk pids, malformed JSON, oversized bodies, out-of-range config.
- **Performance** — cached/forced sample latency, concurrent-sample coalescing.
- **End-to-end** — spawns a *sacrificial* busy process, throttles and restores it
  through the real `taskpolicy` path, and asserts the state file and self-guard.
- **Identity & migration** — a record whose stored start time no longer matches
  the live pid is never restored, and a pre-1.2.9 state file is migrated
  atomically.
- **Accessibility** — WCAG AA contrast computed straight from the CSS tokens (both
  themes), plus responsive/a11y/i18n static invariants.

The E2E suite only ever throttles a process the harness spawns itself.
