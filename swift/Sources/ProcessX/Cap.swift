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
    /// The pids this cap SIGSTOPs in its stop phase — every target except one
    /// found already suspended by another tool (lldb, Ctrl-Z, another capper).
    /// Recovery (guardian, startup) SIGCONTs only these, and only while they are
    /// actually in SSTOP, so a process someone else stopped stays stopped.
    ///
    /// Written whenever the set changes and always *before* a pid is stopped for
    /// the first time — not at every duty-cycle edge, which would be ten disk
    /// writes a second. `nil` in a record from a version before 1.2.10, which
    /// recovery treats as "every target".
    var stoppedByUs: [pid_t]? = nil
    var id: String { key }

    enum CodingKeys: String, CodingKey {
        case key, name, percent, targets, at, achieved, paused, origin
        case ownerPid, ownerStartSec, ownerStartUsec, stoppedByUs
    }

    init(key: String, name: String, percent: Double, targets: [CapTarget], at: Date,
         achieved: Double = 0, paused: Bool = false, origin: String = "processx",
         ownerPid: pid_t? = nil, ownerStartSec: UInt64? = nil, ownerStartUsec: UInt64? = nil,
         stoppedByUs: [pid_t]? = nil) {
        self.key = key; self.name = name; self.percent = percent; self.targets = targets
        self.at = at; self.achieved = achieved; self.paused = paused; self.origin = origin
        self.ownerPid = ownerPid; self.ownerStartSec = ownerStartSec; self.ownerStartUsec = ownerStartUsec
        self.stoppedByUs = stoppedByUs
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
        stoppedByUs = try c.decodeIfPresent([pid_t].self, forKey: .stoppedByUs)
    }
}

/// The on-disk list of what is currently suspended-and-resumed by us.
///
/// This file is not a convenience: it is the recovery record. It is written
/// *before* the first SIGSTOP so that a crash one instruction later still leaves
/// something that says which processes need a SIGCONT.
///
/// Two ProcessX instances share the file. `write` replaces only this process's
/// records (matched by `ownerPid` + kernel start time) and leaves every other
/// owner's records in place. The read-modify-write holds an exclusive `flock`
/// on a sibling `*.lock` file — `flock` on `caps.json` itself would not survive
/// the atomic rename `writeAtomically` uses.
enum CapPersistence {
    /// Redirectable so `--selftest` can exercise the real recovery path against a
    /// throwaway file instead of clobbering the record of a running instance.
    nonisolated(unsafe) static var url: URL = {
        SecureIO.processXSupportDirectory().appendingPathComponent("caps.json")
    }()

    private static let zombieStatus: UInt32 = 5 // SZOMB from <sys/proc.h>

    /// Returns false when the record did not reach disk. Callers that are about
    /// to SIGSTOP something must not proceed on false: the guardian can only
    /// resume what it can read.
    ///
    /// Records owned by this process are replaced. Records owned by anyone else
    /// — including a dead owner, which `releaseOrphans` or that owner's guardian
    /// is responsible for — are kept. A bare `write([])` therefore drops our
    /// caps without wiping a live neighbour's.
    @discardableResult
    static func write(_ records: [CapRecord]) -> Bool {
        guard let ok = withExclusiveLock({ () -> Bool in
            let existing = readUnlocked()
            var merged = existing.filter { !isOurRecord($0) }
            for record in records {
                merged.removeAll { $0.key == record.key && $0.ownerPid == record.ownerPid }
                merged.append(record)
            }
            return writeUnlocked(merged)
        }) else { return false }
        return ok
    }

    static func read() -> [CapRecord] { readUnlocked() }

    static func clear() {
        _ = withExclusiveLock { () -> Bool in
            try? FileManager.default.removeItem(at: url)
            return true
        }
    }

    /// True only when `ownerPid` plus a non-zero start time still name a live,
    /// non-zombie process. A pid with no start time is not a live owner: the
    /// kernel recycles pids, and a match on the number alone would protect a
    /// stranger's record or, worse, skip resuming a process whose owner is gone.
    static func ownerIsLive(_ record: CapRecord) -> Bool {
        guard let pid = record.ownerPid, pid > 0,
              let sec = record.ownerStartSec, sec > 0 else { return false }
        let usec = record.ownerStartUsec ?? 0
        guard let info = processBSDInfo(of: pid), info.pbi_status != zombieStatus else { return false }
        return UInt64(info.pbi_start_tvsec) == sec && UInt64(info.pbi_start_tvusec) == usec
    }

    /// Resume and drop records whose owner is not another still-alive ProcessX.
    /// Live owners' targets are not signalled and their records stay on disk.
    /// Returns nil when the lock could not be taken — callers must not guess.
    static func releaseStaleOwners() -> (resumed: Int, kept: Int)? {
        withExclusiveLock {
            let existing = readUnlocked()
            var kept: [CapRecord] = []
            var resumed = 0
            for record in existing {
                if ownerIsLive(record) {
                    kept.append(record)
                    continue
                }
                resumed += resumeStrandedTargets(of: record)
            }
            if kept.isEmpty {
                try? FileManager.default.removeItem(at: url)
            } else {
                _ = writeUnlocked(kept)
            }
            return (resumed, kept.count)
        }
    }

    /// Guardian path: the parent has exited. Resume that parent's records
    /// (and legacy records with no owner) and write back everyone else's.
    static func releaseAfterOwnerExit(parent: pid_t, parentStartSec: UInt64,
                                     parentStartUsec: UInt64) -> Int? {
        withExclusiveLock {
            let existing = readUnlocked()
            var kept: [CapRecord] = []
            var resumed = 0
            for record in existing {
                if belongsToParent(record, parent: parent, parentStartSec: parentStartSec,
                                   parentStartUsec: parentStartUsec) {
                    resumed += resumeStrandedTargets(of: record)
                } else {
                    kept.append(record)
                }
            }
            if kept.isEmpty {
                try? FileManager.default.removeItem(at: url)
            } else {
                _ = writeUnlocked(kept)
            }
            return resumed
        }
    }

    static func isOurRecord(_ record: CapRecord) -> Bool {
        guard let info = processBSDInfo(of: getpid()) else { return false }
        let sec = UInt64(info.pbi_start_tvsec)
        guard sec > 0, record.ownerPid == getpid(), record.ownerStartSec == sec else { return false }
        return (record.ownerStartUsec ?? 0) == UInt64(info.pbi_start_tvusec)
    }

    /// A nil owner is a pre-owner record in the file this guardian was spawned
    /// to watch, same as before 1.2.11. A matching pid with no start time on
    /// either side is still this parent: the older guardian invocation did not
    /// always have a start time to compare.
    private static func belongsToParent(_ record: CapRecord, parent: pid_t,
                                        parentStartSec: UInt64, parentStartUsec: UInt64) -> Bool {
        guard let owner = record.ownerPid else { return true }
        guard owner == parent else { return false }
        if parentStartSec == 0 || record.ownerStartSec == nil { return true }
        return record.ownerStartSec == parentStartSec && record.ownerStartUsec == parentStartUsec
    }

    private static func lockFileURL() -> URL {
        url.deletingPathExtension().appendingPathExtension("lock")
    }

    /// `flock` is not held across `rename`, so the lock lives on a sibling file
    /// that is never replaced. Nil means the lock could not be acquired and the
    /// body did not run.
    private static func withExclusiveLock<T>(_ body: () -> T) -> T? {
        let parent = url.deletingLastPathComponent()
        if parent.lastPathComponent == "ProcessX" {
            _ = SecureIO.ensureDirectory(parent, mode: 0o700)
        }
        let fd = lockFileURL().path.withCString { Darwin.open($0, O_RDWR | O_CREAT | O_CLOEXEC, 0o600) }
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { return nil }
        defer { _ = flock(fd, LOCK_UN) }
        _ = fchmod(fd, 0o600)
        return body()
    }

    private static func readUnlocked() -> [CapRecord] {
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([CapRecord].self, from: data) else { return [] }
        return list
    }

    private static func writeUnlocked(_ records: [CapRecord]) -> Bool {
        guard let data = try? JSONEncoder().encode(records) else { return false }
        let parent = url.deletingLastPathComponent()
        if parent.lastPathComponent == "ProcessX" {
            _ = SecureIO.ensureDirectory(parent, mode: 0o700)
        }
        return SecureIO.writeAtomically(data, to: url, mode: 0o600)
    }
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

/// Crash recovery for one record, shared by the guardian and startup
/// `releaseOrphans`: SIGCONT a target only if this cap stopped it
/// (`stoppedByUs`, or every target for a pre-1.2.10 record), it is still the
/// same process, and the kernel says it is stopped right now. A process lldb or
/// Ctrl-Z suspended is left exactly as it was.
@discardableResult
func resumeStrandedTargets(of record: CapRecord) -> Int {
    let ours = record.stoppedByUs.map(Set.init)
    var resumed = 0
    for t in record.targets {
        if let ours, !ours.contains(t.pid) { continue }
        guard isSameProcess(t.pid, path: t.path, startedAtSec: t.startedAtSec, startedAtUsec: t.startedAtUsec),
              processBSDInfo(of: t.pid)?.pbi_status == Sampler.stoppedStatus else { continue }
        if kill(t.pid, SIGCONT) == 0 { resumed += 1 }
    }
    return resumed
}

// MARK: - emergency resume

/// The last line of defence inside the process.
///
/// Backed by `ProcessXShims` (`CapEmergencyShim.c`): a 4-slot table with
/// lock-free readers and serialized writers, published with seq_cst atomics,
/// and a pure-C `sigaction` handler that only calls `kill(2)`, restores the
/// previous disposition and re-raises. Zero Swift runtime calls inside signal
/// context. The table holds only the pids a cap has *actually* SIGSTOPped right
/// now, so a crash never resumes a process another tool suspended.
enum CapEmergency {
    static func set(_ pids: [pid_t]) {
        pids.withUnsafeBufferPointer { buf in
            px_cap_emergency_set(buf.baseAddress, buf.count)
        }
    }

    static func resumeAll() {
        px_cap_emergency_resume_all()
    }

    /// The published table, read with the signal handler's own reader protocol.
    static func snapshot() -> [pid_t] {
        var buf = [pid_t](repeating: 0, count: Int(PX_CAP_EMERGENCY_CAPACITY))
        let n = buf.withUnsafeMutableBufferPointer { px_cap_emergency_snapshot($0.baseAddress, $0.count) }
        return Array(buf.prefix(min(n, buf.count)))
    }

    static func install() {
        px_cap_emergency_install()
    }

    /// Arm the calling thread. 0 on success. Used to cover GCD workers that
    /// already existed when `install()` ran — the pthread hook only sees
    /// threads that start afterwards.
    @discardableResult
    static func armCallingThread() -> Int32 {
        px_cap_emergency_thread_altstack()
    }

    static func callingThreadHasAltStack() -> Bool {
        px_cap_emergency_thread_has_altstack() != 0
    }

    /// 1 when a pthread created after `install()` already has an alt stack.
    static func probeNewThread() -> Int32 {
        px_cap_emergency_probe_new_thread()
    }
}
// MARK: - guardian

/// `processx-capguard --cap-guardian <parent-pid> <caps.json | @env> [<start-sec> <start-usec>]`
/// — a second copy of this binary that does nothing but outlive a SIGKILL.
///
/// The helper only SIGCONTs processes this tool left stopped. It has no hard
/// stop path. A controlling terminal does not block that release.
///
/// The shipped app runs it from `Contents/Helpers/processx-capguard`, so its
/// kernel `p_comm` is `processx-capgua`, not `ProcessX`: `killall -9 ProcessX`
/// and `pkill -9 ProcessX` match `p_comm` and leave it alone. The list path
/// travels in the environment (`@env`) rather than argv, so even `pkill -f
/// ProcessX` — which matches the argument string — does not see the
/// `…/Application Support/ProcessX/caps.json` path and kill it too.
enum CapGuardian {
    private static let zombieStatus: UInt32 = 5 // SZOMB from <sys/proc.h>

    /// File name of the helper copy; its 16-byte `p_comm` is `processx-capgua`.
    static let helperName = "processx-capguard"
    /// argv placeholder meaning "read the list path from the environment".
    static let listFromEnv = "@env"
    static let listEnvKey = "PROCESSX_CAPS_LIST"

    static func run(parent: pid_t, listPath: String,
                    parentStartSec: UInt64 = 0, parentStartUsec: UInt64 = 0) -> Never {
        let resolved = listPath == listFromEnv
            ? (ProcessInfo.processInfo.environment[listEnvKey] ?? "")
            : listPath
        guard !resolved.isEmpty else {
            FileHandle.standardError.write(Data("ProcessX cap guardian: no caps list path\n".utf8))
            exit(2)
        }
        CapPersistence.url = URL(fileURLWithPath: resolved)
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

        let resumed = CapPersistence.releaseAfterOwnerExit(
            parent: parent, parentStartSec: parentStartSec, parentStartUsec: parentStartUsec
        ) ?? 0
        FileHandle.standardError.write(Data("ProcessX cap guardian: resumed \(resumed) process(es)\n".utf8))
        exit(0)
    }
}

// MARK: - the capper

/// One pid's CPU meter: last cumulative ticks, when they were read, and the
/// rate (% of one core) over the interval before that.
struct PidMeter {
    var ticks: UInt64
    var at: CFAbsoluteTime
    var rate: Double?
    /// True only once this pid actually measured busy (`> hotJoinPct` or needed
    /// for `hotCoverage`), never merely because its baseline `rate` was `nil`.
    var everHot: Bool = false
    /// Consecutive measured steps where a confirmed-hot pid stayed below `hotStayPct`
    /// even after normalizing by `runFraction`. Prevents a single starved 4–10 ms
    /// slice on an oversubscribed host from evicting a live burner into 1 s of
    /// uncapped execution.
    var quietSteps: Int = 0
}

/// `p_stat` via `PROC_PIDT_SHORTBSDINFO` — the SSTOP check without the path
/// and credential copy-out of the full BSD info.
func processStatus(of pid: pid_t) -> UInt32? {
    var info = proc_bsdshortinfo()
    let n = proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdshortinfo>.size))
    guard n == Int32(MemoryLayout<proc_bsdshortinfo>.size) else { return nil }
    return info.pbsi_status
}

private final class LiveCap {
    let key: String
    let name: String
    var percent: Double
    var targets: [CapTarget]
    /// Share of each period the group is allowed to run. Starts at 1 so an app
    /// that was never going to hit its cap is never stopped for it.
    var runFraction: Double = 1
    /// Actual `run / (run + stop)` delivered in the last period (accounts for
    /// timer wakeup jitter and `maxStopMs`), so the multiplicative controller
    /// scales from the true duty cycle rather than the nominal request.
    var deliveredFraction: Double?
    var running = true
    /// Time of the last controller step; 0 = the next step only takes a baseline.
    var lastStamp: CFAbsoluteTime = 0
    /// Per-pid CPU meter. Hot pids are read every period; the rest about once a
    /// second, and the group's CPU is the sum of each pid's latest rate.
    var meters: [pid_t: PidMeter] = [:]
    /// The pids worth stopping (see `Capper.recomputeHot`); nil = not known
    /// yet, so every target is treated as hot.
    var hot: Set<pid_t>?
    var lastFullRead: CFAbsoluteTime = 0
    /// EVFILT_PROC kqueue: NOTE_EXIT / NOTE_EXEC for every watched target, so
    /// identity is re-checked by the kernel instead of by polling paths.
    var kq: Int32 = -1
    /// Targets with a live exit/exec knote. Identity of these is guaranteed by
    /// draining `kq` right before signalling.
    var watched: [pid_t: (sec: UInt64, usec: UInt64)] = [:]
    /// Reused receive buffer for `Capper.drain`.
    var events: [kevent64_s] = Array(repeating: kevent64_s(), count: 16)
    /// Targets we could not watch (kqueue unavailable): verified the old way,
    /// with `isSameProcess`, before every signal.
    var unwatched: Set<pid_t> = []
    /// The continuation the cap's one timer runs next.
    var pending: (() -> Void)?
    var achieved: Double = 0
    var paused = false
    let at: Date
    /// Bumped to invalidate scheduled continuations when a cap is replaced.
    var gen: Int
    /// PIDs that *we* SIGSTOPped in the current stop phase, so we never SIGCONT
    /// a process that was already stopped by another tool (e.g. a debugger).
    /// Exact at every instant; this is what the in-process emergency table holds.
    var stoppedByUs: Set<pid_t> = []
    /// PIDs this cap duty-cycles (persisted as `CapRecord.stoppedByUs`): every
    /// target except one found already suspended by another tool. Changes only
    /// when membership changes, so it can be written to disk before the first
    /// stop without writing on every edge.
    var dutyPids: Set<pid_t> = []
    /// Set once a recovery-record write failed for this cap, so the user hears
    /// about it once rather than every period.
    var reportedPersistFailure = false
    /// Set once this cap has told the user a member was left running because
    /// it has a controlling terminal.
    var reportedTerminalRefusal = false
    /// The cap's one strict-leeway timer, created once and re-armed for every
    /// duty-cycle edge (no per-edge timer source allocation).
    var timer: DispatchSourceTimer?

    init(key: String, name: String, percent: Double, targets: [CapTarget], gen: Int, at: Date = Date()) {
        self.key = key; self.name = name; self.percent = percent
        self.targets = targets; self.gen = gen; self.at = at
        kq = kqueue()
    }

    /// Cancel the timer and close the kqueue. Idempotent.
    func shutdown() {
        pending = nil
        timer?.cancel()
        timer = nil
        if kq >= 0 { close(kq); kq = -1 }
        watched.removeAll()
        unwatched.removeAll()
    }

    deinit { if kq >= 0 { close(kq) } }

    private static let selfInfo = processBSDInfo(of: getpid())

    var record: CapRecord {
        CapRecord(key: key, name: name, percent: percent, targets: targets, at: at,
                  achieved: achieved, paused: paused,
                  ownerPid: getpid(),
                  ownerStartSec: Self.selfInfo.map { UInt64($0.pbi_start_tvsec) },
                  ownerStartUsec: Self.selfInfo.map { UInt64($0.pbi_start_tvusec) },
                  stoppedByUs: dutyPids.sorted())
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
    private static let minRunMs = 4
    /// Longest stop window when `minRunMs` or scheduling jitter on a loaded host
    /// delivers more run time than a 200 ms period's share allows. Stretching the
    /// stop phase preserves the closed-loop duty cycle (`actualRun / (actualRun + stop)`)
    /// instead of saturating above target under multi-process load.
    private static let maxStopMs = 800
    private static var minFraction: Double { Double(minRunMs) / Double(minRunMs + maxStopMs) }
    /// How much of the way to the newly-computed ideal we move each period.
    /// Below ~1 the loop damps overshoot on bursty processes.
    private static let gain = 0.6
    /// Step interval while a cap is not biting (measured and running free) or is
    /// paused. A cap that is not stopping anything needs no 5 Hz control loop;
    /// it re-engages within one of these once the group gets busy.
    private static let idleStepMs = 1000
    /// How often every target (not just the hot set) is re-measured.
    private static let fullReadInterval = 0.95
    /// The hot set covers at least this share of the group's CPU …
    private static let hotCoverage = 0.95
    /// … plus any pid above this (% of one core) — or above `hotStayPct` if it
    /// is already hot, so a pid the cap is holding down doesn't fall out of the
    /// set just because the cap is working.
    private static let hotJoinPct = 1.0
    private static let hotStayPct = 0.25
    private static let hotEvictQuietSteps = 8

    private let queue = DispatchQueue(label: "processx.cap", qos: .userInteractive)

    /// Arm whatever GCD thread is serving `processx.cap`. Idempotent.
    func armEmergencyAltStack() {
        queue.sync { _ = CapEmergency.armCallingThread() }
    }

    /// Self-test: the cap queue's thread has an alt stack after arming.
    func workerHasAltStack() -> Bool {
        queue.sync { CapEmergency.callingThreadHasAltStack() }
    }
    private var caps: [String: LiveCap] = [:]      // queue-confined
    private var generation = 0
    /// Disables App Nap / TAL timer coalescing while at least one cap is active.
    private var latencyActivity: NSObjectProtocol?

    // Guardian process state (queue-confined). The guardian is our own child,
    // spawned with posix_spawn, so its pid cannot be recycled until we reap it.
    private var guardianPid: pid_t = 0
    private var guardianSpawnedAt: CFAbsoluteTime = 0
    private var guardianFailures = 0
    private var nextGuardianAttempt: CFAbsoluteTime = 0
    private var guardianAttempts = 0
    /// Last time `ensureGuardian` checked a live guardian (waitpid); a healthy
    /// guardian is checked at most once a second, not every 200 ms period.
    private var lastGuardianCheck: CFAbsoluteTime = 0

    /// Called on the main queue when a cap is refused or degraded because its
    /// recovery record could not be written.
    var onPersistFailure: ((String) -> Void)?

    /// Called on the main queue when a hard stop was refused because the
    /// target has a controlling terminal, or that fact could not be read.
    /// Nothing was SIGSTOP'd for that pid.
    var onHardCapRefusal: ((String) -> Void)?

    /// Self-test hook: spawn this executable as the guardian instead of the
    /// bundled helper. Production leaves it nil.
    nonisolated(unsafe) static var guardianExecutableOverride: String?

    // MARK: reads

    func snapshot() -> [CapRecord] {
        queue.sync { caps.values.map(\.record).sorted { $0.at > $1.at } }
    }

    /// How many times a guardian spawn was attempted. Self-test only.
    var guardianSpawnAttempts: Int { queue.sync { guardianAttempts } }

    /// The current guardian's pid, 0 if none. Self-test only.
    var currentGuardianPid: pid_t { queue.sync { guardianPid } }

    /// Reconcile in-memory caps with `caps.json` on disk.
    /// If an external tool (like agentic-sysadmin) cleared or modified a cap from disk,
    /// drop the in-memory cap so its duty-cycle loop immediately terminates and processes are resumed.
    /// This also makes a lost or unwritable recovery record fail safe: a cap the
    /// disk does not know about is released, never left holding processes.
    func reconcileWithDisk() {
        queue.async {
            let onDisk = CapPersistence.read()
            let ourOnDiskKeys = Set(onDisk.filter(CapPersistence.isOurRecord).map(\.key))
            for key in Array(self.caps.keys) {
                if !ourOnDiskKeys.contains(key) {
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
                if existing.targets.isEmpty {
                    self.clearLocked(key)
                    return
                }
                existing.percent = percent
                self.persist()
                Audit.log("CAP      key=\(key) name=\(name) pct=\(Int(percent)) (updated)")
                return
            }
            self.generation += 1
            let c = LiveCap(key: key, name: name, percent: percent, targets: [], gen: self.generation)
            // Admission verifies identity, stamps kernel start time, and arms the
            // exit/exec watch; a pid that is already gone (or reused) never becomes
            // a target. Nothing is stopped here.
            c.targets = targets.compactMap { self.admit(c, $0) }
            guard !c.targets.isEmpty else {
                c.shutdown()
                if targets.contains(where: {
                    ControllingTerminal.decision(pid: $0.pid, path: $0.path,
                                                startedAtSec: $0.startedAtSec,
                                                startedAtUsec: $0.startedAtUsec) == .refuseTerminal
                }) {
                    self.reportHardCapRefusal(
                        "Can't cap \(name) — \(ControllingTerminal.explanation(state: .present, offerSlowDown: false) ?? "it has a controlling terminal")"
                    )
                }
                return
            }
            self.caps[key] = c
            // Order is load-bearing: the recovery record and the guardian must both
            // exist before any process is suspended, not after. A record that did
            // not reach disk means no cap at all.
            guard self.persist() else {
                self.caps.removeValue(forKey: key)
                c.shutdown()
                self.persist()
                Audit.log("CAP      key=\(key) name=\(name) REFUSED: recovery record not written to \(CapPersistence.url.path)")
                self.reportPersistFailure("Can't cap \(name) — couldn't write the crash-recovery record, so nothing was suspended")
                return
            }
            self.beginLatencyActivityIfNeeded()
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
                self.drain(c)              // an exec'd target we stopped is resumed here
                // Unconditional for PIDs we stopped: a pending suspend continuation
                // may already be queued, and `step` stops honouring the duty cycle
                // from its next run — this makes the release immediate.
                for t in c.targets where c.stoppedByUs.contains(t.pid)
                    && isSameProcess(t.pid, path: t.path, startedAtSec: t.startedAtSec, startedAtUsec: t.startedAtUsec) {
                    _ = kill(t.pid, SIGCONT)
                }
                c.stoppedByUs.removeAll()
                c.running = true
                self.publishEmergency()
            }
            // Either way the controller restarts from a clean slate: the CPU
            // measured across a pause boundary describes two different regimes.
            c.lastStamp = 0
            c.runFraction = 1
            c.deliveredFraction = nil
            c.meters.removeAll()
            c.hot = nil
            self.persist()
            Audit.log("CAP      key=\(key) \(paused ? "paused (app in front)" : "resumed")")
            // A paused cap steps once a second; un-pausing re-engages now rather
            // than at the next idle tick. `scheduleAfter` keeps one pending
            // continuation per cap, so this cannot fork a second loop.
            if !paused { self.step(key: key, gen: c.gen) }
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
                    let before = c.targets
                    self.retarget(c, to: list)
                    if c.targets.isEmpty {
                        self.clearLocked(key)
                        continue
                    }
                    if c.targets != before { changed = true }
                }
            }
            // Only touch the disk when the pid set actually moved — this runs every
            // two seconds for as long as a cap is held.
            if changed { self.persist() }
        }
    }

    // MARK: - internals (all queue-confined)

    private func reportPersistFailure(_ message: String) {
        guard let cb = onPersistFailure else { return }
        DispatchQueue.main.async { cb(message) }
    }

    private func reportHardCapRefusal(_ message: String) {
        guard let cb = onHardCapRefusal else { return }
        DispatchQueue.main.async { cb(message) }
    }

    private func clearLocked(_ key: String) {
        guard let c = caps[key] else { return }
        // Before removal, so the emergency table keeps covering what we stopped
        // until the SIGCONTs below; resumes an exec'd target we stopped.
        drain(c)
        caps.removeValue(forKey: key)
        c.gen = -1                                   // strands any pending continuation
        // Full identity check here, not the kqueue: uncapping is rare and is the
        // one path that must be right even if the watch was never armed.
        for t in c.targets where c.stoppedByUs.contains(t.pid)
            && isSameProcess(t.pid, path: t.path, startedAtSec: t.startedAtSec, startedAtUsec: t.startedAtUsec) {
            _ = kill(t.pid, SIGCONT)
        }
        c.shutdown()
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
        // Settle exits/execs (and unwatched prunes) first, so a pid that died and
        // was reused since the last sample is treated as the newcomer it is.
        drain(c)
        pruneUnwatched(c)
        var freshByPid: [pid_t: CapTarget] = [:]
        for f in fresh where freshByPid[f.pid] == nil { freshByPid[f.pid] = f }

        func sameIdentity(_ cur: CapTarget, _ incoming: CapTarget) -> Bool {
            guard cur.pid == incoming.pid, cur.path == incoming.path else { return false }
            if incoming.startedAtSec > 0 {
                return cur.startedAtSec == incoming.startedAtSec && cur.startedAtUsec == incoming.startedAtUsec
            }
            return true
        }

        var dropped: Set<pid_t> = []
        for t in c.targets {
            if let incoming = freshByPid[t.pid], sameIdentity(t, incoming) { continue }
            if c.stoppedByUs.remove(t.pid) != nil,
               isSameProcess(t.pid, path: t.path, startedAtSec: t.startedAtSec, startedAtUsec: t.startedAtUsec) {
                _ = kill(t.pid, SIGCONT)
            }
            c.dutyPids.remove(t.pid)
            dropped.insert(t.pid)
        }
        if !dropped.isEmpty { forget(c, dropped, alive: true) }

        let keptByPid = Dictionary(uniqueKeysWithValues: c.targets.map { ($0.pid, $0) })
        var updatedTargets: [CapTarget] = []
        var newTargets: [CapTarget] = []
        var seenPids: Set<pid_t> = []
        for f in fresh where seenPids.insert(f.pid).inserted {
            if let kept = keptByPid[f.pid] {
                updatedTargets.append(kept)
            } else if let admitted = admit(c, f) {
                updatedTargets.append(admitted)
                newTargets.append(admitted)
            }
        }
        c.targets = updatedTargets
        publishEmergency()
        if !newTargets.isEmpty {
            // Persist the new target list before anything can stop a newly
            // discovered helper; `stopTargets` additionally refuses to stop a pid
            // whose membership in `stoppedByUs` did not reach disk.
            persist()
            if !c.running {
                stopTargets(c, newTargets)
            }
            // A newly joined helper brings its lifetime CPU ticks; reset the baseline
            // so the next period does not mistake that jump for a 10000% CPU burst.
            c.lastStamp = 0
        }
    }

    /// Write the recovery record and republish the emergency table.
    /// Returns false when the record did not reach disk.
    @discardableResult
    private func persist() -> Bool {
        let ok = CapPersistence.write(caps.values.map(\.record))
        publishEmergency()
        return ok
    }

    /// The in-process emergency table: exactly the pids currently SIGSTOPped by
    /// us, plus `pending` — pids about to be stopped, published *before* the
    /// signal so a crash between the two is still covered.
    private func publishEmergency(pending: [pid_t] = []) {
        var pids: [pid_t] = pending
        for c in caps.values { pids.append(contentsOf: c.stoppedByUs) }
        CapEmergency.set(pids)
    }

    // MARK: identity — kqueue instead of polling

    private static let zombieStatus: UInt32 = 5 // SZOMB from <sys/proc.h>

    /// Admit `t` as a target of `c`: verify identity, arm an EVFILT_PROC
    /// NOTE_EXIT|NOTE_EXEC watch, then verify again. The second check closes the
    /// window between the first and EV_ADD (a pid that died and was reused in
    /// between has a different start time), so once admitted a watched pid
    /// cannot change identity without an event reaching `kq` first — and `kq`
    /// is drained before every signal batch. Without a kqueue the target is
    /// still admitted, but verified with `isSameProcess` before every signal,
    /// exactly as before 1.2.12.
    private func admit(_ c: LiveCap, _ t: CapTarget) -> CapTarget? {
        guard t.pid > 0, let info = processBSDInfo(of: t.pid), info.pbi_status != Self.zombieStatus,
              executablePath(of: t.pid) == t.path else { return nil }
        let sec = UInt64(info.pbi_start_tvsec), usec = UInt64(info.pbi_start_tvusec)
        if t.startedAtSec > 0, sec != t.startedAtSec || usec != t.startedAtUsec { return nil }
        // Same gate as the signal itself. A controlling terminal, or a read
        // that failed, never becomes a target. Uncap does not come through here.
        switch ControllingTerminal.decision(pid: t.pid, path: t.path, startedAtSec: sec, startedAtUsec: usec) {
        case .allow:
            break
        case .refuseTerminal, .refuseUnknown, .refuseIdentity:
            return nil
        }
        let verified = CapTarget(pid: t.pid, path: t.path, startedAtSec: sec, startedAtUsec: usec)
        if c.kq >= 0 {
            // kevent64 for registration *and* drain: XNU fixes a kqueue's flavour
            // on first use, and kevent64 reads nothing from knotes added through
            // legacy kevent() (measured: exits and execs went unseen).
            var ev = kevent64_s(ident: UInt64(t.pid), filter: Int16(EVFILT_PROC),
                                flags: UInt16(EV_ADD | EV_ENABLE | EV_CLEAR),
                                fflags: UInt32(NOTE_EXIT) | UInt32(NOTE_EXEC), data: 0, udata: 0, ext: (0, 0))
            if kevent64(c.kq, &ev, 1, nil, 0, 0, nil) == 0 {
                guard let again = processBSDInfo(of: t.pid), again.pbi_status != Self.zombieStatus,
                      UInt64(again.pbi_start_tvsec) == sec, UInt64(again.pbi_start_tvusec) == usec,
                      executablePath(of: t.pid) == t.path else {
                    unwatch(c, t.pid)
                    return nil
                }
                c.watched[t.pid] = (sec, usec)
                c.unwatched.remove(t.pid)
                return verified
            }
            if errno == ESRCH { return nil }
        }
        c.unwatched.insert(t.pid)
        return verified
    }

    private func unwatch(_ c: LiveCap, _ pid: pid_t) {
        guard c.kq >= 0 else { return }
        var ev = kevent64_s(ident: UInt64(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_DELETE),
                            fflags: 0, data: 0, udata: 0, ext: (0, 0))
        _ = kevent64(c.kq, &ev, 1, nil, 0, 0, nil)
    }

    /// True while `pid` is still the process admitted under that pid: alive,
    /// not a zombie, same kernel start time. Survives exec (same process,
    /// new image), which is what makes it the right check for a resume.
    private func stillAdmitted(_ c: LiveCap, _ pid: pid_t) -> Bool {
        guard let id = c.watched[pid], let info = processBSDInfo(of: pid),
              info.pbi_status != Self.zombieStatus else { return false }
        return UInt64(info.pbi_start_tvsec) == id.sec && UInt64(info.pbi_start_tvusec) == id.usec
    }

    /// Apply pending exit/exec events without blocking. Runs at the top of every
    /// step and right before every SIGSTOP batch, so a watched pid is signalled
    /// only after the kernel has said whether it is still the process admitted.
    /// An exec'd target is resumed if we stopped it (it is the same process) and
    /// dropped — the next sample re-admits it under its new image if it still
    /// belongs to the group. An exited one is simply forgotten.
    ///
    /// `kevent64` with `KEVENT_FLAG_IMMEDIATE`, not `kevent` with a zero
    /// timeout: measured, the zero-timeout form (and `poll` on the kqueue) costs
    /// the process one wakeup per call even with nothing pending — 10 extra
    /// wakeups a second while a cap is biting. The immediate flag costs none.
    private func drain(_ c: LiveCap) {
        guard c.kq >= 0, !c.watched.isEmpty else { return }
        var exited: Set<pid_t> = [], execed: Set<pid_t> = []
        let cap = c.events.count
        while true {
            let n = Int(kevent64(c.kq, nil, 0, &c.events, Int32(cap), UInt32(KEVENT_FLAG_IMMEDIATE), nil))
            guard n > 0 else { break }
            for i in 0..<n {
                let e = c.events[i]
                let pid = pid_t(truncatingIfNeeded: e.ident)
                if e.fflags & UInt32(NOTE_EXIT) != 0 || e.flags & (UInt16(EV_EOF) | UInt16(EV_ERROR)) != 0 {
                    exited.insert(pid)
                } else if e.fflags & UInt32(NOTE_EXEC) != 0 {
                    execed.insert(pid)
                }
            }
            if n < cap { break }
        }
        guard !exited.isEmpty || !execed.isEmpty else { return }
        execed.subtract(exited)
        // An exit report for a pid we stopped that is, on a second look, still
        // the admitted process (a spurious EV_EOF or EV_ERROR) must not strand it.
        for pid in exited.union(execed) where c.stoppedByUs.contains(pid) && stillAdmitted(c, pid) {
            _ = kill(pid, SIGCONT)
        }
        if !exited.isEmpty { forget(c, exited, alive: false) }
        if !execed.isEmpty { forget(c, execed, alive: true) }
    }

    /// Drop `pids` from `c` entirely. Callers have already resumed anything that
    /// needed resuming.
    private func forget(_ c: LiveCap, _ pids: Set<pid_t>, alive: Bool) {
        for pid in pids {
            if c.watched.removeValue(forKey: pid) != nil, alive { unwatch(c, pid) }
            c.unwatched.remove(pid)
            c.meters.removeValue(forKey: pid)
            c.hot?.remove(pid)
        }
        c.targets.removeAll { pids.contains($0.pid) }
        c.stoppedByUs.subtract(pids)
        c.dutyPids.subtract(pids)
        publishEmergency()
    }

    /// The pre-1.2.12 per-period prune, now only for targets without a watch.
    private func pruneUnwatched(_ c: LiveCap) {
        guard !c.unwatched.isEmpty else { return }
        let gone = Set(c.targets.filter { t in
            c.unwatched.contains(t.pid)
                && !isSameProcess(t.pid, path: t.path, startedAtSec: t.startedAtSec, startedAtUsec: t.startedAtUsec)
        }.map(\.pid))
        if !gone.isEmpty { forget(c, gone, alive: false) }
    }

    /// May `t` be signalled right now? Watched: yes once `drain` has run (it
    /// would have been forgotten otherwise). Unwatched: full identity check.
    private func signallable(_ c: LiveCap, _ t: CapTarget) -> Bool {
        if c.watched[t.pid] != nil { return true }
        return c.unwatched.contains(t.pid)
            && isSameProcess(t.pid, path: t.path, startedAtSec: t.startedAtSec, startedAtUsec: t.startedAtUsec)
    }

    // MARK: duty cycle

    /// SIGSTOP each candidate that is still the same process, has no controlling
    /// terminal, and was not already suspended by someone else. A pid joins
    /// `dutyPids` — and so the on-disk `stoppedByUs` the guardian reads — before
    /// its first SIGSTOP; if that write fails, the pid is not stopped. Callers
    /// `drain` first.
    ///
    /// The controlling-terminal read runs again immediately before each
    /// SIGSTOP and once more after it. A pid that gained a tty in that window
    /// is continued, because this cap is the one that stopped it and the
    /// identity still matches. A reused pid is not signalled.
    private func stopTargets(_ c: LiveCap, _ candidates: [CapTarget]) {
        var toStop: [CapTarget] = []
        var membershipChanged = false
        var dropTerminal: [pid_t] = []
        for t in candidates {
            guard signallable(c, t) else { continue }
            switch hardStopDecision(c, t, dropTerminal: &dropTerminal, membershipChanged: &membershipChanged) {
            case .stop:
                break
            case .skip:
                continue
            }
            if !c.stoppedByUs.contains(t.pid),
               processStatus(of: t.pid) == Sampler.stoppedStatus {
                // Already stopped by something else (e.g. lldb): not ours to
                // stop, and not ours to resume after a crash either.
                if c.dutyPids.remove(t.pid) != nil { membershipChanged = true }
                continue
            }
            toStop.append(t)
        }
        if !dropTerminal.isEmpty {
            forget(c, Set(dropTerminal), alive: true)
            noteTerminalRefusal(c, count: dropTerminal.count)
        }
        let newcomers = toStop.filter { !c.dutyPids.contains($0.pid) }.map(\.pid)
        if !newcomers.isEmpty { c.dutyPids.formUnion(newcomers); membershipChanged = true }
        if membershipChanged, !persist() {
            // The guardian could not find these after a SIGKILL: don't stop them.
            c.dutyPids.subtract(newcomers)
            let refused = Set(newcomers)
            toStop.removeAll { refused.contains($0.pid) }
            if !refused.isEmpty && !c.reportedPersistFailure {
                c.reportedPersistFailure = true
                Audit.log("CAP      key=\(c.key) recovery record write failed; \(refused.count) pid(s) left running")
                reportPersistFailure("Cap on \(c.name) is not holding — couldn't write the crash-recovery record")
            }
        }
        guard !toStop.isEmpty else { return }
        publishEmergency(pending: toStop.map(\.pid))
        var lateDrop: [pid_t] = []
        for t in toStop {
            // Recheck immediately before the signal.
            switch hardStopDecision(c, t, dropTerminal: &lateDrop, membershipChanged: &membershipChanged) {
            case .stop:
                break
            case .skip:
                continue
            }
            guard kill(t.pid, SIGSTOP) == 0 else { continue }
            switch ControllingTerminal.decision(pid: t.pid, path: t.path,
                                                startedAtSec: t.startedAtSec,
                                                startedAtUsec: t.startedAtUsec) {
            case .allow:
                c.stoppedByUs.insert(t.pid)
            case .refuseTerminal:
                _ = kill(t.pid, SIGCONT)
                c.stoppedByUs.remove(t.pid)
                c.dutyPids.remove(t.pid)
                lateDrop.append(t.pid)
            case .refuseUnknown:
                // The stop landed but the re-read did not. Keep the hold so the
                // next successful read can release or continue it. Do not SIGCONT
                // a pid we can no longer identify.
                c.stoppedByUs.insert(t.pid)
            case .refuseIdentity:
                c.stoppedByUs.remove(t.pid)
                c.dutyPids.remove(t.pid)
            }
        }
        if !lateDrop.isEmpty {
            forget(c, Set(lateDrop), alive: true)
            noteTerminalRefusal(c, count: lateDrop.count)
            persist()
        }
        publishEmergency()
    }

    private enum HardStopChoice { case stop, skip }

    /// `.skip` means do not SIGSTOP. A confirmed controlling terminal releases
    /// a hold this cap owns and is recorded in `dropTerminal`. An unknown read
    /// or a pid reuse signals nothing and leaves an existing hold for a later
    /// read that can still prove identity.
    private func hardStopDecision(_ c: LiveCap, _ t: CapTarget, dropTerminal: inout [pid_t],
                                  membershipChanged: inout Bool) -> HardStopChoice {
        switch ControllingTerminal.decision(pid: t.pid, path: t.path,
                                            startedAtSec: t.startedAtSec,
                                            startedAtUsec: t.startedAtUsec) {
        case .allow:
            return .stop
        case .refuseTerminal:
            if c.stoppedByUs.contains(t.pid) {
                _ = kill(t.pid, SIGCONT)
            }
            if c.stoppedByUs.remove(t.pid) != nil { membershipChanged = true }
            if c.dutyPids.remove(t.pid) != nil { membershipChanged = true }
            if !dropTerminal.contains(t.pid) { dropTerminal.append(t.pid) }
            return .skip
        case .refuseUnknown, .refuseIdentity:
            return .skip
        }
    }

    private func noteTerminalRefusal(_ c: LiveCap, count: Int) {
        guard count > 0, !c.reportedTerminalRefusal else { return }
        c.reportedTerminalRefusal = true
        let why = ControllingTerminal.explanation(state: .present, offerSlowDown: false)
            ?? "it has a controlling terminal"
        Audit.log("CAP      key=\(c.key) left \(count) controlling-terminal pid(s) running")
        reportHardCapRefusal("Can't hard-cap part of \(c.name) — \(why)")
    }

    /// Stop the hot set: every pid that matters to the group's CPU. Stopping
    /// 84 idle helpers to hold 6 busy ones costs 168 signals a period and
    /// changes nothing the cap can measure.
    private func suspend(_ c: LiveCap) {
        guard c.running else { return }
        drain(c)
        stopTargets(c, c.targets.filter { isHot(c, $0.pid) })
        c.running = false
    }

    private func isHot(_ c: LiveCap, _ pid: pid_t) -> Bool {
        guard let hot = c.hot else { return true }
        return hot.contains(pid) || c.meters[pid]?.rate == nil
    }

    private func resume(_ c: LiveCap) {
        guard !c.running else { return }
        for pid in c.stoppedByUs {
            if c.watched[pid] == nil {
                guard let t = c.targets.first(where: { $0.pid == pid }), signallable(c, t) else { continue }
            }
            _ = kill(pid, SIGCONT)
        }
        c.stoppedByUs.removeAll()
        c.running = true
        publishEmergency()
    }

    /// Read CPU for the pids that need it this step — the hot set every period,
    /// everything about once a second — and return the group's CPU (% of one
    /// core) as the sum of each pid's latest rate, nil while nothing has a rate.
    private func measure(_ c: LiveCap, now: CFAbsoluteTime) -> Double? {
        let full = c.hot == nil || now - c.lastFullRead >= Self.fullReadInterval
        // Pids without a rate are hot by default; re-rank as soon as they have
        // one, so idle helpers stop being stopped after one period, not one second.
        let rerank = full || c.targets.contains { c.meters[$0.pid]?.rate == nil }
        for t in c.targets {
            let pid = t.pid
            if !full, let hot = c.hot, !hot.contains(pid), c.meters[pid] != nil { continue }
            guard let ticks = Self.cpuTicks(pid) else { continue }
            if var m = c.meters[pid] {
                if ticks >= m.ticks, now > m.at {
                    let rate = Double(ticks - m.ticks) * Sampler.ticksToNanos / 1_000_000_000 / (now - m.at) * 100
                    m.rate = rate
                    let confirmedHot = m.everHot && (c.hot?.contains(pid) ?? false)
                    let activeShare = max(c.deliveredFraction ?? c.runFraction, 0.02)
                    let effectiveRate = confirmedHot ? (rate / activeShare) : rate
                    if effectiveRate > Self.hotStayPct {
                        m.quietSteps = 0
                    } else if confirmedHot {
                        m.quietSteps &+= 1
                    }
                } else {
                    m.rate = nil                     // counter went backwards: re-baseline
                }
                m.ticks = ticks
                m.at = now
                c.meters[pid] = m
            } else {
                c.meters[pid] = PidMeter(ticks: ticks, at: now, rate: nil)
            }
        }
        if full { c.lastFullRead = now }
        if rerank { recomputeHot(c) }
        var total = 0.0, any = false
        for t in c.targets {
            if let r = c.meters[t.pid]?.rate { total += r; any = true }
        }
        return any ? total : nil
    }

    /// The hot set: every pid above `hotJoinPct` (`hotStayPct` awake-equivalent
    /// with an 8-step grace streak if already hot), every pid with no rate yet,
    /// and then the busiest of the rest until at least `hotCoverage` of the
    /// group's CPU is inside.
    private func recomputeHot(_ c: LiveCap) {
        let was = c.hot
        let activeShare = max(c.deliveredFraction ?? c.runFraction, 0.02)
        var hot: Set<pid_t> = []
        var rest: [(pid: pid_t, rate: Double)] = []
        var total = 0.0, covered = 0.0
        for t in c.targets {
            guard var m = c.meters[t.pid], let r = m.rate else { hot.insert(t.pid); continue }
            total += r
            let confirmedHot = m.everHot && (was?.contains(t.pid) ?? false)
            let awakeRate = confirmedHot ? (r / activeShare) : r
            let keepHot = confirmedHot && (awakeRate > Self.hotStayPct || m.quietSteps < Self.hotEvictQuietSteps)
            if keepHot || (!confirmedHot && r > Self.hotJoinPct) {
                hot.insert(t.pid)
                covered += r
                if !m.everHot {
                    m.everHot = true
                    m.quietSteps = 0
                    c.meters[t.pid] = m
                }
            } else {
                if m.everHot {
                    m.everHot = false
                    m.quietSteps = 0
                    c.meters[t.pid] = m
                }
                if r > 0 { rest.append((t.pid, r)) }
            }
        }
        if covered < Self.hotCoverage * total {
            rest.sort { $0.rate > $1.rate }
            for e in rest {
                guard covered < Self.hotCoverage * total else { break }
                hot.insert(e.pid)
                covered += e.rate
                if var m = c.meters[e.pid], !m.everHot {
                    m.everHot = true
                    m.quietSteps = 0
                    c.meters[e.pid] = m
                }
            }
        }
        c.hot = hot
    }

    /// One period: settle identity, measure, correct, then run-then-stop on the
    /// cap's timer.
    private func step(key: String, gen: Int) {
        guard let c = caps[key], c.gen == gen else { return }

        ensureGuardian()
        drain(c)
        pruneUnwatched(c)

        guard !c.targets.isEmpty else {
            caps.removeValue(forKey: key)
            c.shutdown()
            persist()
            if caps.isEmpty {
                stopGuardian()
                endLatencyActivityIfIdle()
            }
            Audit.log("UNCAP    key=\(key) name=\(c.name) (all processes exited)")
            return
        }

        // Paused: keep the loop alive (so exits are still noticed and un-pausing
        // needs no restart), but never stop anything and never measure — the
        // controller starts clean when the pause ends.
        if c.paused {
            resume(c)
            c.achieved = 0
            scheduleAfter(ms: Self.idleStepMs, for: c) { [weak self] in
                self?.step(key: key, gen: gen)
            }
            return
        }

        let now = CFAbsoluteTimeGetCurrent()
        let measured = c.lastStamp > 0
        let groupCPU = measure(c, now: now)
        if measured, let achieved = groupCPU {
            c.achieved = achieved
            // CPU is very nearly linear in run time, so the ideal fraction is
            // just the current one scaled by how far off we are. An idle group
            // (achieved ≈ 0) is pushed back to full speed: a cap is a ceiling,
            // never a floor.
            let target = max(c.percent, 0.5)
            let basis = c.deliveredFraction ?? c.runFraction
            let ideal = achieved < 0.05 ? 1.0 : min(1.0, basis * target / achieved)
            c.runFraction = min(1, max(Self.minFraction, c.runFraction + Self.gain * (ideal - c.runFraction)))
        }
        c.lastStamp = now

        let runMs = min(Self.periodMs,
                        max(Self.minRunMs, Int((c.runFraction * Double(Self.periodMs)).rounded())))
        resume(c)

        guard runMs < Self.periodMs else {
            // Not biting. Once measured, check back once a second rather than
            // five times; until then, measure again at the normal period.
            c.deliveredFraction = 1.0
            let next = measured && groupCPU != nil ? Self.idleStepMs : Self.periodMs
            scheduleAfter(ms: next, for: c) { [weak self] in
                self?.step(key: key, gen: gen)
            }
            return
        }
        let targetFraction = c.runFraction
        let resumedAt = CFAbsoluteTimeGetCurrent()
        scheduleAfter(ms: runMs, for: c) { [weak self] in
            guard let self, let c = self.caps[key], c.gen == gen else { return }
            // Paused since this period began: skip the stop, keep the schedule.
            if !c.paused { self.suspend(c) }
            let actualRunMs = max(Double(runMs), (CFAbsoluteTimeGetCurrent() - resumedAt) * 1000.0)
            let f = max(Self.minFraction, min(0.995, targetFraction))
            let idealStopMs = Int((actualRunMs * (1.0 - f) / f).rounded())
            let stopMs = min(Self.maxStopMs, max(Self.periodMs - runMs, idealStopMs))
            c.deliveredFraction = actualRunMs / max(1.0, actualRunMs + Double(stopMs))
            self.scheduleAfter(ms: stopMs, for: c) { [weak self] in
                self?.step(key: key, gen: gen)
            }
        }
    }

    /// Arm the cap's single timer for `block`, replacing whatever was pending.
    /// One timer source per cap for its whole life, re-armed per edge — never
    /// more than one continuation in flight, so a direct `step` call (unpause)
    /// cannot start a second loop.
    private func scheduleAfter(ms: Int, for c: LiveCap, _ block: @escaping () -> Void) {
        c.pending = block
        let deadline = DispatchTime.now() + .milliseconds(ms)
        if let t = c.timer {
            t.schedule(deadline: deadline, leeway: .milliseconds(0))
            return
        }
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.setEventHandler { [weak c] in
            guard let c, let next = c.pending else { return }
            c.pending = nil
            next()
        }
        t.schedule(deadline: deadline, leeway: .milliseconds(0))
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

    /// Retry delay after the n-th consecutive guardian failure: 0.5 s, 1 s, 2 s …
    /// capped at 60 s. `step` asks for a guardian every 200 ms; without this a
    /// guardian that cannot start (or dies on launch) was respawned five times a
    /// second per cap, with an audit line each time.
    static func guardianBackoff(afterFailures n: Int) -> Double {
        guard n > 0 else { return 0 }
        return min(60, 0.5 * pow(2, Double(n - 1)))
    }

    /// The executable to run as the guardian, and whether it carries a name
    /// distinct from `ProcessX` (the bundled helper, or a sibling copy in a dev
    /// build). Falls back to our own binary — which still works, but shares
    /// `ProcessX`'s name and so dies to `killall -9 ProcessX`.
    static func guardianExecutable() -> (path: String, distinctName: Bool)? {
        if let o = guardianExecutableOverride { return (o, Self.hasDistinctName(o)) }
        let helper = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/\(CapGuardian.helperName)").path
        if FileManager.default.isExecutableFile(atPath: helper) { return (helper, true) }
        guard let me = Bundle.main.executableURL?.path ?? executablePath(of: getpid()) else { return nil }
        let sibling = ((me as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent(CapGuardian.helperName)
        if FileManager.default.isExecutableFile(atPath: sibling) { return (sibling, true) }
        return (me, false)
    }

    private static func hasDistinctName(_ path: String) -> Bool {
        (path as NSString).lastPathComponent != "ProcessX"
    }

    /// True while our guardian child is alive. Reaps it if it has exited; an exit
    /// we did not ask for counts as a failure and arms the backoff.
    private func guardianAlive() -> Bool {
        guard guardianPid > 0 else { return false }
        var status: Int32 = 0
        let r = waitpid(guardianPid, &status, WNOHANG)
        if r == 0 { return true }
        // Exited (reaped now) or already gone: either way it is not guarding.
        Audit.log("CAPGUARD pid=\(guardianPid) exited unexpectedly (status \(status))")
        guardianPid = 0
        registerGuardianFailure()
        return false
    }

    private func registerGuardianFailure() {
        guardianFailures += 1
        nextGuardianAttempt = CFAbsoluteTimeGetCurrent() + Self.guardianBackoff(afterFailures: guardianFailures)
    }

    private func ensureGuardian() {
        // A live guardian is our unreaped child; checking it (waitpid) once a
        // second is plenty. With no guardian, `nextGuardianAttempt` already
        // paces respawns, so the backoff schedule is unchanged.
        let now = CFAbsoluteTimeGetCurrent()
        if guardianPid > 0, now - lastGuardianCheck < 1.0 { return }
        lastGuardianCheck = now
        if guardianAlive() {
            // A guardian that has stayed up for a while has earned a clean slate.
            if guardianFailures > 0, CFAbsoluteTimeGetCurrent() - guardianSpawnedAt > 30 { guardianFailures = 0 }
            return
        }
        guard CFAbsoluteTimeGetCurrent() >= nextGuardianAttempt else { return }
        guardianAttempts += 1
        guard let exe = Self.guardianExecutable() else {
            registerGuardianFailure()
            Audit.log("CAPGUARD failed to start: no executable")
            return
        }
        let selfInfo = processBSDInfo(of: getpid())
        let startSec = selfInfo.map { String($0.pbi_start_tvsec) } ?? "0"
        let startUsec = selfInfo.map { String($0.pbi_start_tvusec) } ?? "0"
        let argv = [CapGuardian.helperName, "--cap-guardian", String(getpid()),
                    CapGuardian.listFromEnv, startSec, startUsec]
        var env = ProcessInfo.processInfo.environment
        env[CapGuardian.listEnvKey] = CapPersistence.url.path
        let envp = env.map { "\($0.key)=\($0.value)" }
        switch Self.spawn(exe.path, argv: argv, env: envp) {
        case .success(let pid):
            guardianPid = pid
            guardianSpawnedAt = CFAbsoluteTimeGetCurrent()
            Audit.log("CAPGUARD started pid=\(pid) exe=\((exe.path as NSString).lastPathComponent)"
                      + (exe.distinctName ? "" : " (shares ProcessX's name: no helper found)"))
        case .failure(let err):
            // Not fatal — CapEmergency still covers every catchable death, and
            // startup releaseOrphans covers the rest — but the SIGKILL hole is
            // open, so it belongs in the log.
            registerGuardianFailure()
            Audit.log("CAPGUARD failed to start: errno \(err.code) (retry in "
                      + String(format: "%.1fs", Self.guardianBackoff(afterFailures: guardianFailures)) + ")")
        }
    }

    /// posix_spawn with an explicit argv[0], stdio on /dev/null, and every other
    /// descriptor closed in the child.
    static func spawn(_ path: String, argv: [String], env: [String]) -> Result<pid_t, POSIXError> {
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // The caller is a GCD worker thread, which runs with most signals
        // blocked; the child inherits that mask across exec. Without resetting it
        // the guardian ignores the SIGTERM `stopGuardian` sends and lives on.
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        posix_spawnattr_setsigmask(&attr, &emptyMask)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigdefault(&attr, &allSignals)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
        var fa: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fa)
        defer { posix_spawn_file_actions_destroy(&fa) }
        posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0)

        let cArgv: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        let cEnv: [UnsafeMutablePointer<CChar>?] = env.map { strdup($0) } + [nil]
        defer {
            cArgv.forEach { free($0) }
            cEnv.forEach { free($0) }
        }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, path, &fa, &attr, cArgv, cEnv)
        guard rc == 0 else { return .failure(POSIXError(POSIXErrorCode(rawValue: rc) ?? .EIO)) }
        return .success(pid)
    }

    private func stopGuardian() {
        guard guardianPid > 0 else { return }
        let pid = guardianPid
        guardianPid = 0
        guardianFailures = 0
        nextGuardianAttempt = 0
        // Still our unreaped child, so the pid cannot have been recycled.
        _ = kill(pid, SIGTERM)
        DispatchQueue.global(qos: .utility).async {
            var status: Int32 = 0
            _ = waitpid(pid, &status, 0)
        }
        Audit.log("CAPGUARD stopped")
    }

    // MARK: startup recovery

    /// Layer 4, called once at launch: if a previous run died holding processes
    /// suspended (and the guardian died with it — e.g. a name-based `killall -9`
    /// that matched both, or a logout), let them go. Caps are deliberately *not*
    /// re-established — inheriting an invisible suspension across a crash is how
    /// you get an app that mysteriously stutters.
    static func releaseOrphans() {
        let stale = CapPersistence.read()
        guard !stale.isEmpty else { return }
        guard let result = CapPersistence.releaseStaleOwners() else {
            Audit.log("CAPRESUME startup could not lock caps.json; left it untouched")
            return
        }
        if result.resumed > 0 {
            Audit.log("CAPRESUME startup released \(result.resumed) process(es) left by a previous run")
        }
        if result.kept > 0 {
            Audit.log("CAPRESUME startup left \(result.kept) cap(s) owned by another live ProcessX")
        }
    }
}
