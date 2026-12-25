---
name: processx
description: Headless macOS telemetry, reversible PRIO_DARWIN_BG throttling, and build-guarded disk cleanup via ProcessX --json CLI.
---

# ProcessX Agent CLI (`--json`)

Use `ProcessX` (or `processx` symlinked to `ProcessX`) in headless `--json` mode to inspect macOS CPU/GPU/memory/swap/APFS headroom, reversibly throttle runaway background processes (`PRIO_DARWIN_BG`), and safely reclaim dev caches without launching a GUI window.

## When to Use

- Machine feels sluggish, fans spin, or `swapoutsPerSec` / VM pressure rises during builds, browser runs, or agent loops.
- You need structured JSON telemetry before deciding what to throttle or clean.
- You want to pipe `diskx scan --json` (or `asys dev-scan --json`) into `processx cleanup --from-stdin` with strict safety guards.

## Subcommands

```sh
# 1. System telemetry + top processes (default: --limit 10 --sort cpu)
ProcessX status --json [--limit 15] [--sort cpu|mem]

# 2. Reversible PRIO_DARWIN_BG throttle / restore (by PID or app/process name)
ProcessX slow <app-or-pid> --json
ProcessX unslow <app-or-pid> --json

# 2b. Hard-cap preflight. Reports the kernel gate and never signals.
ProcessX cap <app-or-pid> --json

# 3. Build-guarded disk cleanup (defaults to --dry-run; --apply required to delete)
ProcessX cleanup --dry-run --json
ProcessX cleanup --apply --json

# 4. Composable pipe from DiskX / ASYS
diskx scan --json | ProcessX cleanup --from-stdin --dry-run --json
diskx scan --json | ProcessX cleanup --from-stdin --apply --json

# 5. Line-oriented JSON REPL with session tracking and one-command undo
ProcessX repl --json
# Commands inside REPL: status | slow <target> | unslow <target> | cap <target> | cleanup [--apply] | undo | session | quit
```

## `--json` Response Schemas (`schemaVersion: 1`)

### `status --json`
```json
{
  "schemaVersion": 1,
  "timestamp": "2026-12-16T13:30:00Z",
  "cpu": { "cores": 12, "busyPct": 24.5, "loadAvg1m": 3.1, "loadAvg5m": 2.8, "loadAvg15m": 2.5 },
  "gpu": { "deviceUtilizationPct": 8 },
  "memory": {
    "usedBytes": 18253611008, "totalBytes": 34359738368, "compressedBytes": 2147483648,
    "pressure": "normal", "swapUsedBytes": 0, "swapTotalBytes": 0, "swapFreeBytes": 0,
    "swapEncrypted": false, "swapActivity": "none", "pageoutsPerSec": 0, "swapoutsPerSec": 0
  },
  "disk": {
    "volumePath": "/System/Volumes/Data", "volumeName": "Macintosh HD",
    "totalBytes": 994662584320, "availableBytes": 214748364800,
    "availableForImportantUsageBytes": 236223201280, "purgeableBytes": 21474836480,
    "health": "healthy"
  },
  "diagnosis": {
    "diskHealth": "healthy", "swapActivity": "none", "headroomRatio": null,
    "isHeadroomTight": false, "headline": "...", "detail": "...", "hint": "..."
  },
  "slowedDownCount": 4,
  "throttleStoreCount": 1,
  "topProcesses": [
    {
      "pid": 1234, "ppid": 1, "name": "node", "path": "/opt/homebrew/bin/node",
      "group": "node", "cpuPct": 95.2, "rssBytes": 536870912, "priority": 31,
      "isSlowed": false, "isProtected": false,
      "controllingTerminal": "absent", "hardCapRefusal": null
    }
  ]
}
```

### `slow` / `unslow` `--json`
```json
{
  "schemaVersion": 1,
  "action": "slow",
  "target": "node",
  "pid": 1234,
  "name": "node",
  "priorState": "normal",
  "newState": "background",
  "changed": true,
  "matchedCount": 1,
  "protectedSkipped": [],
  "results": [
    {
      "pid": 1234, "name": "node", "path": "/opt/homebrew/bin/node",
      "priorState": "normal", "newState": "background", "changed": true, "skippedReason": null
    }
  ]
}
```

### `cleanup` `--json`
```json
{
  "schemaVersion": 1,
  "mode": "dry-run",
  "fromStdin": true,
  "activeBuilds": { "rustProcesses": [], "xcodeProcesses": [], "rustActive": false, "xcodeActive": false },
  "totalReclaimableBytes": 871784448,
  "totalSelectedBytes": 871784448,
  "totalSelectedFiles": 420,
  "items": [],
  "stdinCandidates": [
    { "path": "/Users/me/.npm/_cacache", "title": "npm cache", "owner": "npm", "detector": "package-caches", "reclaimableBytes": 871784448, "fileCount": 420 }
  ],
  "rejected": [
    { "path": "~/.claude/projects", "reason": "blocked by DiskCleanup safety denylist" }
  ],
  "execution": null
}
```
When `--apply` is passed, `execution` contains `beforeFreeBytes`, `afterFreeBytes`, `measuredFreeDeltaBytes`, `measuredReclaimedBytes`, `estimatedUnlinkedBytes`, `deletedFiles`, and `errors`.

## Safety Invariants (Never Bypassed)

1. **Terminal & System Protection (`Policy.swift`)**: `slow` unconditionally skips `ProcessX` itself, critical macOS daemons (`WindowServer`, `launchd`, `Finder`, etc.), terminals (`Terminal`, `iTerm2`, `Ghostty`, `Warp`, `Alacritty`, `kitty`, `WezTerm`), shells (`zsh`, `bash`, `sh`, `fish`, `tmux`, `screen`), terminal helpers (`orca-terminal-host`, `iTermServer*`), and other-user processes, reporting them in `protectedSkipped`.
2. **PID-Reuse Identity Guard (`isSameProcess`)**: Every `slow`/`unslow` verifies `(pid, executablePath, pbi_start_tvsec, pbi_start_tvusec)` immediately before `setpriority(PRIO_DARWIN_BG)`.
3. **Safe-by-Default Cleanup**: `cleanup` defaults to `--dry-run` unless `--apply` is explicitly passed.
4. **Denylist + `O_NOFOLLOW_ANY` (`DiskCleanup.swift`)**: Unconditionally rejects AI agent logs/state (`~/.claude`, `~/.codex`, `~/.grok`, `orca`, `~/Library/Application Support/{Claude,Cursor,Codex}`), source repos (`.git`, `node_modules`), `~/.ssh`, `.env`, `~/Documents`, `~/Desktop`, and symlinks. Deletions open roots with `openat(..., O_NOFOLLOW_ANY)` and unlink via `unlinkat`.
5. **Active Build Guards**: Protects Rust incremental targets when `cargo`/`rustc`/`rust-analyzer` is running, and Xcode `DerivedData`/`CoreSimulator` when `xcodebuild`/`swiftc`/`swift-frontend` is running.
6. **Controlling-terminal hard cap**: `cap` only reports the gate. It never sends SIGSTOP or SIGCONT. A process with a controlling terminal, or one whose terminal could not be read, is refused. `slow` of a job that has a controlling terminal stays allowed when Slow Down is safe. Shells, terminals, and terminal helpers stay protected either way.
