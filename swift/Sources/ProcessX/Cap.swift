import Darwin
import Foundation
import ProcessXShims

// MARK: - records

/// One process under a cap. Path + kernel start time (sec, usec) is the
/// identity guard: a recycled pid must never be resumed — or worse, suspended —
/// on the strength of the number alone.
struct CapTarget: Codable, Equatable {
    let pid: pid_t
    let path: String
    let startedAtSec: UInt64
    let startedAtUsec: UInt64

    init(pid: pid_t, path: String, startedAtSec: UInt64 = 0, startedAtUsec: UInt64 = 0) {
        self.pid = pid
        self.path = path
        self.startedAtSec = startedAtSec
        self.startedAtUsec = startedAtUsec
    }

    enum CodingKeys: String, CodingKey {
        case pid, path, startedAtSec, startedAtUsec
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pid = try c.decode(pid_t.self, forKey: .pid)
        path = try c.decode(String.self, forKey: .path)
        startedAtSec = try c.decodeIfPresent(UInt64.self, forKey: .startedAtSec) ?? 0
        startedAtUsec = try c.decodeIfPresent(UInt64.self, forKey: .startedAtUsec) ?? 0
    }
}

/// A cap applies to a whole `ProcGroup`, not a pid: an app is its helpers, and
/// suspending Chrome's browser process while its 90 renderers run flat out would
/// hold nothing under anything.
struct CapRecord: Codable, Equatable, Identifiable {
    let key: String            // ProcGroup.key
    let name: String
    var percent: Double        // % of ONE core — the same unit as the CPU column
    var targets: [CapTarget]
    var at: Date
    /// Last measured CPU for the whole capped set, so the UI can show whether the
    /// cap is actually holding.
    var achieved: Double = 0
    /// Held but not enforcing, because the app is currently in the foreground.
    /// You should never be looking at a window that is suspended most of the
    /// time — but that is a reason to stop *enforcing* a cap, not to forget it.
    var paused: Bool = false
    /// Origin of this cap: "processx" or "asys".
    var origin: String = "processx"
    /// Owner ProcessX instance identity so a late `--cap-guardian` never
    /// clobbers a `caps.json` rewritten by a newer ProcessX instance.
    var ownerPid: pid_t? = nil
    var ownerStartSec: UInt64? = nil
    var ownerStartUsec: UInt64? = nil
    var id: String { key }

    enum CodingKeys: String, CodingKey {
        case key, name, percent, targets, at, achieved, paused, origin
        case ownerPid, ownerStartSec, ownerStartUsec
    }

    init(key: String, name: String, percent: Double, targets: [CapTarget], at: Date,
         achieved: Double = 0, paused: Bool = false, origin: String = "processx",
         ownerPid: pid_t? = nil, ownerStartSec: UInt64? = nil, ownerStartUsec: UInt64? = nil) {
        self.key = key; self.name = name; self.percent = percent; self.targets = targets
        self.at = at; self.achieved = achieved; self.paused = paused; self.origin = origin
        self.ownerPid = ownerPid; self.ownerStartSec = ownerStartSec; self.ownerStartUsec = ownerStartUsec
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        name = try c.decode(String.self, forKey: .name)
        percent = try c.decode(Double.self, forKey: .percent)
        targets = try c.decode([CapTarget].self, forKey: .targets)
        at = try c.decode(Date.self, forKey: .at)
        achieved = try c.decodeIfPresent(Double.self, forKey: .achieved) ?? 0
        paused = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? false
        origin = try c.decodeIfPresent(String.self, forKey: .origin) ?? "processx"
        ownerPid = try c.decodeIfPresent(pid_t.self, forKey: .ownerPid)
        ownerStartSec = try c.decodeIfPresent(UInt64.self, forKey: .ownerStartSec)
        ownerStartUsec = try c.decodeIfPresent(UInt64.self, forKey: .ownerStartUsec)
    }
}

/// The on-disk list of what is currently suspended-and-resumed by us.
///
/// This file is not a convenience: it is the recovery record. It is written
/// *before* the first SIGSTOP so that a crash one instruction later still leaves
/// something that says which processes need a SIGCONT.
enum CapPersistence {
    /// Redirectable so `--selftest` can exercise the real recovery path against a
    /// throwaway file instead of clobbering the record of a running instance.
    nonisolated(unsafe) static var url: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ProcessX", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("caps.json")
    }()

    static func write(_ records: [CapRecord]) {
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func read() -> [CapRecord] {
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([CapRecord].self, from: data) else { return [] }
        return list
    }

    static func clear() { try? FileManager.default.removeItem(at: url) }
}

/// `proc_pidpath` for one pid — the identity check, available outside Sampler.
func executablePath(of pid: pid_t) -> String? {
    var buf = [CChar](repeating: 0, count: 4 * 1024)
    guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
    return String(cString: buf)
}

/// Lightweight BSD process info (`PROC_PIDTBSDINFO`) for start-time & status checks.
func processBSDInfo(of pid: pid_t) -> proc_bsdinfo? {
    var info = proc_bsdinfo()
    let n = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
    guard n == Int32(MemoryLayout<proc_bsdinfo>.size) else { return nil }
    return info
}

/// Verifies that `pid` still refers to the same executable and (when non-zero)
/// the same kernel start time `(pbi_start_tvsec, pbi_start_tvusec)`.
func isSameProcess(_ pid: pid_t, path: String, startedAtSec: UInt64 = 0, startedAtUsec: UInt64 = 0) -> Bool {
    guard pid > 0, executablePath(of: pid) == path else { return false }
    if startedAtSec > 0 {
        guard let info = processBSDInfo(of: pid) else { return false }
        guard UInt64(info.pbi_start_tvsec) == startedAtSec &&
              UInt64(info.pbi_start_tvusec) == startedAtUsec else { return false }
    }
    return true
}

// MARK: - emergency resume

/// The last line of defence, and the reason a cap is safe to ship.
///
/// Backed by `ProcessXShims` (`CapEmergencyShim.c`): double-buffered C arrays
/// published with C11 release/acquire atomics and a pure-C `sigaction` handler
/// that only calls `kill(2)` and restores `errno`. Zero Swift runtime calls
/// inside signal context.
enum CapEmergency {
    static func set(_ pids: [pid_t]) {
        pids.withUnsafeBufferPointer { buf in
            px_cap_emergency_set(buf.baseAddress, buf.count)
        }
    }

    static func resumeAll() {
        px_cap_emergency_resume_all()
    }

    static func install() {
        px_cap_emergency_install()
    }
}

// MARK: - guardian

/// `ProcessX --cap-guardian <parent-pid> <caps.json> [<start-sec> <start-usec>]`
/// — a second copy of this binary that does nothing but outlive a SIGKILL.
enum CapGuardian {
    private static let zombieStatus: UInt32 = 5 // SZOMB from <sys/proc.h>

    static func run(parent: pid_t, listPath: String,
                    parentStartSec: UInt64 = 0, parentStartUsec: UInt64 = 0) -> Never {
        CapPersistence.url = URL(fileURLWithPath: listPath)
        _ = setsid()

        var waitedViaKqueue = false
        let kq = kqueue()
        if kq >= 0 {
            defer { close(kq) }
            var ev = kevent(ident: UInt(parent), filter: Int16(EVFILT_PROC),
                            flags: UInt16(EV_ADD | EV_ENABLE | EV_ONESHOT),
                            fflags: UInt32(NOTE_EXIT), data: 0, udata: nil)
            if kevent(kq, &ev, 1, nil, 0, nil) == 0 {
                // Verify parent identity *after* EV_ADD: if the parent died and
                // its PID was reused during cold binary launch, the knote is
                // attached to a stranger.
                var parentStillSame = true
                if parentStartSec > 0 {
                    if let info = processBSDInfo(of: parent),
                       UInt64(info.pbi_start_tvsec) == parentStartSec,
                       UInt64(info.pbi_start_tvusec) == parentStartUsec,
                       info.pbi_status != zombieStatus {
                        parentStillSame = true
                    } else {
                        parentStillSame = false
                        waitedViaKqueue = true
                    }
                }
                if parentStillSame {
                    var out = kevent()
                    while true {
                        let rc = kevent(kq, nil, 0, &out, 1, nil)
                        if rc > 0 {
                            if (out.flags & UInt16(EV_ERROR)) != 0 || (out.fflags & UInt32(NOTE_EXIT)) != 0 {
                                waitedViaKqueue = true
                                break
                            }
                            continue
                        }
                        if rc == 0 { continue }
                        if errno != EINTR { break }
                    }
                }
            } else if errno == ESRCH {
                waitedViaKqueue = true
            }
        }

        // Only poll if kqueue itself was unavailable or failed unexpectedly;
        // never poll `kill(pid, 0)` after `NOTE_EXIT` (zombies or recycled PIDs).
        if !waitedViaKqueue {
            while let info = processBSDInfo(of: parent), info.pbi_status != zombieStatus {
                if parentStartSec > 0,
                   UInt64(info.pbi_start_tvsec) != parentStartSec ||
                   UInt64(info.pbi_start_tvusec) != parentStartUsec {
                    break
                }
                usleep(250_000)
            }
        }

        var resumed = 0
        let allRecords = CapPersistence.read()
        var hasForeignRecords = false
        for record in allRecords {
            if let owner = record.ownerPid {
                let sameOwner = owner == parent &&
                    (parentStartSec == 0 || record.ownerStartSec == nil ||
                     (record.ownerStartSec == parentStartSec && record.ownerStartUsec == parentStartUsec))
                if !sameOwner {
                    hasForeignRecords = true
                    continue
                }
            }
            for t in record.targets {
                guard isSameProcess(t.pid, path: t.path,
                                    startedAtSec: t.startedAtSec, startedAtUsec: t.startedAtUsec) else {
                    continue
                }
                if kill(t.pid, SIGCONT) == 0 { resumed += 1 }
            }
        }
        if !hasForeignRecords {
            CapPersistence.clear()
        }
        FileHandle.standardError.write(Data("ProcessX cap guardian: resumed \(resumed) process(es)\n".utf8))
        exit(0)
    }
}

// MARK: - the capper

private final class LiveCap {
    let key: String
    let name: String
    var percent: Double
    var targets: [CapTarget]
    /// Share of each period the group is allowed to run. Starts at 1 so an app
    /// that was never going to hit its cap is never stopped for it.
    var runFraction: Double = 1
    var running = true
    var lastTicks: UInt64 = 0
    var lastStamp: CFAbsoluteTime = 0
    var achieved: Double = 0
    var paused = false
    let at: Date
    /// Bumped to invalidate scheduled continuations when a cap is replaced.
    var gen: Int
    /// PIDs that *we* actually sent SIGSTOP to, so we never SIGCONT a process
    /// that was already stopped by another tool (e.g. a debugger).
    var stoppedByUs: Set<pid_t> = []
    /// Active strict-leeway timer for this cap's current duty-cycle edge.
    var timer: DispatchSourceTimer?

    init(key: String, name: String, percent: Double, targets: [CapTarget], gen: Int, at: Date = Date()) {
        self.key = key; self.name = name; self.percent = percent
        self.targets = targets; self.gen = gen; self.at = at
    }

    private static let selfInfo = processBSDInfo(of: getpid())

    var record: CapRecord {
        CapRecord(key: key, name: name, percent: percent, targets: targets, at: at,
                  achieved: achieved, paused: paused,
                  ownerPid: getpid(),
                  ownerStartSec: Self.selfInfo.map { UInt64($0.pbi_start_tvsec) },
                  ownerStartUsec: Self.selfInfo.map { UInt64($0.pbi_start_tvusec) })
    }
}

/// Holds a group of processes under a CPU percentage by duty-cycling
/// SIGSTOP/SIGCONT — the only mechanism macOS offers for a hard cap.
///
/// There is no per-process CPU quota to ask for: `RLIMIT_CPU_USAGE_MONITOR` only
/// *notices* a breach (it notifies or raises EXC_RESOURCE), it can't hold a
/// process under a number. So the cap is closed-loop instead: run the group for
/// part of each period, measure what it actually got, and adjust.
///
/// Every mutation runs on `queue`; nothing here touches the main thread.
final class Capper: @unchecked Sendable {
    /// 200 ms is the compromise: short enough that a capped UI still repaints
    /// several times a second, long enough that two signals per period is noise.
    private static let periodMs = 200
    /// Never freeze completely. A group always gets a sliver of every period, so a
    /// capped app can still process a quit request and can still be measured.
    /// The floor is also the limit of the feature: a cap can't hold a process
    /// below ~2 % of what it would use unconstrained.
    private static let minRunMs = 4
    private static var minFraction: Double { Double(minRunMs) / Double(periodMs) }
    /// How much of the way to the newly-computed ideal we move each period.
    /// Below ~1 the loop damps overshoot on bursty processes.
    private static let gain = 0.6

    private let queue = DispatchQueue(label: "processx.cap", qos: .userInitiated)
    private var caps: [String: LiveCap] = [:]      // queue-confined
    private var generation = 0
    private var guardian: Process?
    /// Disables App Nap / TAL timer coalescing while at least one cap is active.
    private var latencyActivity: NSObjectProtocol?

    // MARK: reads

    func snapshot() -> [CapRecord] {
        queue.sync { caps.values.map(\.record).sorted { $0.at > $1.at } }
    }

    /// Reconcile in-memory caps with `caps.json` on disk.
    /// If an external tool (like agentic-sysadmin) cleared or modified a cap from disk,
    /// drop the in-memory cap so its duty-cycle loop immediately terminates and processes are resumed.
    func reconcileWithDisk() {
        queue.async {
            let onDisk = CapPersistence.read()
            let onDiskKeys = Set(onDisk.map(\.key))
            for key in Array(self.caps.keys) {
                if !onDiskKeys.contains(key) {
                    self.clearLocked(key)
                }
            }
        }
    }

    // MARK: writes

    /// Create or re-target a cap. `targets` must already have passed the policy gate.
    func set(key: String, name: String, percent: Double, targets: [CapTarget]) {
        queue.async {
            if let existing = self.caps[key] {
                self.retarget(existing, to: targets)
                existing.percent = percent
                self.persist()
                Audit.log("CAP      key=\(key) name=\(name) pct=\(Int(percent)) (updated)")
                return
            }
            self.generation += 1
            let c = LiveCap(key: key, name: name, percent: percent, targets: targets, gen: self.generation)
            self.caps[key] = c
            self.beginLatencyActivityIfNeeded()
            // Order is load-bearing: the recovery record and the guardian must both
            // exist before any process is suspended, not after.
            self.persist()
            self.ensureGuardian()
            Audit.log("CAP      key=\(key) name=\(name) pct=\(Int(percent)) pids=\(targets.count)")
            self.step(key: key, gen: c.gen)
        }
    }

    func clear(_ key: String) {
        queue.async { self.clearLocked(key) }
    }

    /// Stop enforcing a cap without forgetting it, and resume enforcing later.
    ///
    /// This is what focus does. Deleting the cap instead — which is what the
    /// first version did — throws away an explicit instruction the moment the
    /// user glances at the app they capped, and there is no way to tell that
    /// from the app having decided to stop on its own.
    func setPaused(_ key: String, _ paused: Bool) {
        queue.async {
            guard let c = self.caps[key], c.paused != paused else { return }
            c.paused = paused
            if paused {
                // Unconditional for PIDs we stopped: a pending suspend continuation
                // may already be queued, and `step` stops honouring the duty cycle
                // from its next run — this makes the release immediate.
                for t in c.targets where c.stoppedByUs.contains(t.pid)
                    && isSameProcess(t.pid, path: t.path, startedAtSec: t.startedAtSec, startedAtUsec: t.startedAtUsec) {
                    _ = kill(t.pid, SIGCONT)
                }
                c.stoppedByUs.removeAll()
                c.running = true
            }
            // Either way the controller restarts from a clean slate: the CPU
            // measured across a pause boundary describes two different regimes.
            c.lastStamp = 0
            c.runFraction = 1
            self.persist()
            Audit.log("CAP      key=\(key) \(paused ? "paused (app in front)" : "resumed")")
        }
    }

    func clearAll() {
        // Array(): clearLocked removes from `caps`, and iterating a dictionary's
        // own key view while mutating it is undefined behaviour.
        queue.async { for key in Array(self.caps.keys) { self.clearLocked(key) } }
    }

    /// Blocking variant for app termination, where an async hop would lose the race
    /// with `exit()`.
    func clearAllSync() {
        queue.sync { for key in Array(self.caps.keys) { self.clearLocked(key) } }
    }

    /// Refresh each cap's pid set from a fresh sample: helpers come and go, and a
    /// cap that only knows the pids it was created with slowly stops capping.
    /// A key missing from `fresh` means the group is gone, so the cap goes with it.
    /// The caller resolves group → pids on the main actor and hands over a plain
    /// value; the cap queue never reaches back into the model.
    func refresh(_ fresh: [String: [CapTarget]]) {
        queue.async {
            var changed = false
            for key in Array(self.caps.keys) {           // clearLocked mutates `caps`
                guard let c = self.caps[key] else { continue }
                guard let list = fresh[key], !list.isEmpty else {
                    self.clearLocked(key)                // persists on its own
                    continue
                }
                if list != c.targets {
                    self.retarget(c, to: list)
                    changed = true
                }
            }
            // Only touch the disk when the pid set actually moved — this runs every
            // two seconds for as long as a cap is held.
            if changed { self.persist() }
        }
    }

    // MARK: - internals (all queue-confined)

    private func clearLocked(_ key: String) {
        guard let c = caps.removeValue(forKey: key) else { return }
        c.gen = -1                                   // strands any pending continuation
        c.timer?.cancel()
        c.timer = nil
        for t in c.targets where c.stoppedByUs.contains(t.pid)
            && isSameProcess(t.pid, path: t.path, startedAtSec: t.startedAtSec, startedAtUsec: t.startedAtUsec) {
            _ = kill(t.pid, SIGCONT)
        }
        c.stoppedByUs.removeAll()
        persist()
        if caps.isEmpty {
            stopGuardian()
            endLatencyActivityIfIdle()
        }
        Audit.log("UNCAP    key=\(c.key) name=\(c.name)")
    }

    /// Swap a cap's pid set, resuming anything being dropped — a target removed
    /// during the stopped phase would otherwise never be resumed by anyone.
    private func retarget(_ c: LiveCap, to fresh: [CapTarget]) {
        let keep = Set(fresh.map(\.pid))
        let existing = Set(c.targets.map(\.pid))
        for t in c.targets where !keep.contains(t.pid) {
            if c.stoppedByUs.remove(t.pid) != nil,
               isSameProcess(t.pid, path: t.path, startedAtSec: t.startedAtSec, startedAtUsec: t.startedAtUsec) {
                _ = kill(t.pid, SIGCONT)
            }
        }
        let newTargets = fresh.filter { !existing.contains($0.pid) }
        c.targets = fresh
        if !newTargets.isEmpty {
            // Persist recovery record and emergency table *before* sending SIGSTOP
            // to any newly discovered helper.
            persist()
            if !c.running {
                for t in newTargets {
                    if isSameProcess(t.pid, path: t.path, startedAtSec: t.startedAtSec, startedAtUsec: t.startedAtUsec),
                       processBSDInfo(of: t.pid)?.pbi_status != Sampler.stoppedStatus {
                        if kill(t.pid, SIGSTOP) == 0 { c.stoppedByUs.insert(t.pid) }
                    }
                }
            }
            // A newly joined helper brings its lifetime CPU ticks; reset the baseline
            // so the next period does not mistake that jump for a 10000% CPU burst.
            c.lastStamp = 0
        }
    }

    private func persist() {
        let records = caps.values.map(\.record)
        CapPersistence.write(records)
        CapEmergency.set(records.flatMap { $0.targets.map(\.pid) })
    }

    private func suspend(_ c: LiveCap) {
        guard c.running else { return }
        for t in c.targets {
            guard isSameProcess(t.pid, path: t.path, startedAtSec: t.startedAtSec, startedAtUsec: t.startedAtUsec) else {
                continue
            }
            if !c.stoppedByUs.contains(t.pid),
               processBSDInfo(of: t.pid)?.pbi_status == Sampler.stoppedStatus {
                continue // already stopped by something else (e.g. lldb)
            }
            if kill(t.pid, SIGSTOP) == 0 {
                c.stoppedByUs.insert(t.pid)
            }
        }
        c.running = false
    }

    private func resume(_ c: LiveCap) {
        guard !c.running else { return }
        for t in c.targets where c.stoppedByUs.contains(t.pid) {
            if isSameProcess(t.pid, path: t.path, startedAtSec: t.startedAtSec, startedAtUsec: t.startedAtUsec) {
                _ = kill(t.pid, SIGCONT)
            }
        }
        c.stoppedByUs.removeAll()
        c.running = true
    }

    /// One period: prune, measure, correct, then run-then-stop on a timer.
    private func step(key: String, gen: Int) {
        guard let c = caps[key], c.gen == gen else { return }

        if guardian == nil || !(guardian?.isRunning ?? false) {
            ensureGuardian()
        }

        c.targets.removeAll { t in
            !isSameProcess(t.pid, path: t.path, startedAtSec: t.startedAtSec, startedAtUsec: t.startedAtUsec)
        }
        guard !c.targets.isEmpty else {
            caps.removeValue(forKey: key)
            c.timer?.cancel()
            c.timer = nil
            persist()
            if caps.isEmpty {
                stopGuardian()
                endLatencyActivityIfIdle()
            }
            Audit.log("UNCAP    key=\(key) name=\(c.name) (all processes exited)")
            return
        }

        // Paused: keep the loop alive (so pruning still runs and un-pausing needs
        // no restart), but never stop anything and never measure — the controller
        // starts clean when the pause ends.
        if c.paused {
            resume(c)
            c.achieved = 0
            scheduleAfter(ms: Self.periodMs, for: c) { [weak self] in
                self?.step(key: key, gen: gen)
            }
            return
        }

        let now = CFAbsoluteTimeGetCurrent()
        let ticks = c.targets.reduce(UInt64(0)) { $0 &+ (Self.cpuTicks($1.pid) ?? 0) }
        // A drop means the target set changed under us; skip one correction rather
        // than feed the controller a negative delta.
        if c.lastStamp > 0, ticks >= c.lastTicks {
            let elapsed = now - c.lastStamp
            if elapsed > 0 {
                let ns = Double(ticks - c.lastTicks) * Sampler.ticksToNanos
                c.achieved = ns / 1_000_000_000 / elapsed * 100
                // CPU is very nearly linear in run time, so the ideal fraction is
                // just the current one scaled by how far off we are. An idle group
                // (achieved ≈ 0) is pushed back to full speed: a cap is a ceiling,
                // never a floor.
                let target = max(c.percent, 0.5)
                let ideal = c.achieved < 0.05 ? 1.0 : min(1.0, c.runFraction * target / c.achieved)
                c.runFraction = min(1, max(Self.minFraction, c.runFraction + Self.gain * (ideal - c.runFraction)))
            }
        }
        c.lastTicks = ticks
        c.lastStamp = now

        let runMs = min(Self.periodMs,
                        max(Self.minRunMs, Int((c.runFraction * Double(Self.periodMs)).rounded())))
        resume(c)

        guard runMs < Self.periodMs else {
            scheduleAfter(ms: Self.periodMs, for: c) { [weak self] in
                self?.step(key: key, gen: gen)
            }
            return
        }
        scheduleAfter(ms: runMs, for: c) { [weak self] in
            guard let self, let c = self.caps[key], c.gen == gen else { return }
            // Paused since this period began: skip the stop, keep the schedule.
            if !c.paused { self.suspend(c) }
            self.scheduleAfter(ms: Self.periodMs - runMs, for: c) { [weak self] in
                self?.step(key: key, gen: gen)
            }
        }
    }

    private func scheduleAfter(ms: Int, for c: LiveCap, _ block: @escaping () -> Void) {
        c.timer?.cancel()
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now() + .milliseconds(ms), leeway: .milliseconds(0))
        t.setEventHandler { [weak t] in
            t?.cancel()
            block()
        }
        c.timer = t
        t.resume()
    }

    private func beginLatencyActivityIfNeeded() {
        guard latencyActivity == nil else { return }
        latencyActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "ProcessX hard CPU cap duty cycle"
        )
    }

    private func endLatencyActivityIfIdle() {
        guard caps.isEmpty, let act = latencyActivity else { return }
        ProcessInfo.processInfo.endActivity(act)
        latencyActivity = nil
    }

    private static func cpuTicks(_ pid: pid_t) -> UInt64? {
        var t = proc_taskinfo()
        let n = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &t, Int32(MemoryLayout<proc_taskinfo>.size))
        guard n == Int32(MemoryLayout<proc_taskinfo>.size) else { return nil }
        return t.pti_total_user &+ t.pti_total_system
    }

    // MARK: guardian lifecycle

    private func ensureGuardian() {
        if let g = guardian, g.isRunning { return }
        guard let exe = Bundle.main.executableURL ?? executablePath(of: getpid()).map(URL.init(fileURLWithPath:))
        else { return }
        let p = Process()
        p.executableURL = exe
        let selfInfo = processBSDInfo(of: getpid())
        let startSec = selfInfo.map { String($0.pbi_start_tvsec) } ?? "0"
        let startUsec = selfInfo.map { String($0.pbi_start_tvusec) } ?? "0"
        p.arguments = ["--cap-guardian", String(getpid()), CapPersistence.url.path, startSec, startUsec]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            guardian = p
            Audit.log("CAPGUARD started pid=\(p.processIdentifier)")
        } catch {
            // Not fatal — CapEmergency still covers every catchable death — but the
            // SIGKILL hole is open, so it belongs in the log.
            Audit.log("CAPGUARD failed to start: \(error)")
        }
    }

    private func stopGuardian() {
        guard let g = guardian else { return }
        guardian = nil
        if g.isRunning { g.terminate() }
        Audit.log("CAPGUARD stopped")
    }

    // MARK: startup recovery

    /// Called once at launch: if a previous run died holding processes suspended
    /// (and the guardian died with it), let them go. Caps are deliberately *not*
    /// re-established — inheriting an invisible suspension across a crash is how
    /// you get an app that mysteriously stutters.
    static func releaseOrphans() {
        let stale = CapPersistence.read()
        guard !stale.isEmpty else { return }
        var resumed = 0
        for record in stale {
            for t in record.targets where isSameProcess(t.pid, path: t.path,
                                                       startedAtSec: t.startedAtSec,
                                                       startedAtUsec: t.startedAtUsec) {
                if kill(t.pid, SIGCONT) == 0 { resumed += 1 }
            }
        }
        CapPersistence.clear()
        Audit.log("CAPRESUME startup released \(resumed) process(es) left by a previous run")
    }
}
