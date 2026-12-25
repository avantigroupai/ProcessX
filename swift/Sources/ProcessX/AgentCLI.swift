import Darwin
import Foundation

/// Headless agent-native CLI (`--json`) and line-oriented REPL for ProcessX.
///
/// Reuses the exact production engines (`Sampler`, `SystemStats`, `Policy`,
/// `ThrottleStore`, `Monitor.setBackgroundIfSameProcess`, `DiskCleanupEngine`,
/// `SystemIntegrations`) with zero GUI/SwiftUI initialization.
enum AgentCLI {
    static let schemaVersion = 1

    // MARK: - Codable Payloads

    struct ErrorPayload: Codable {
        let schemaVersion: Int
        let error: String
    }

    struct CPUStatus: Codable {
        let cores: Int
        let busyPct: Double?
        let loadAvg1m: Double
        let loadAvg5m: Double
        let loadAvg15m: Double
    }

    struct GPUStatus: Codable {
        let deviceUtilizationPct: Int?
    }

    struct MemoryStatus: Codable {
        let usedBytes: UInt64
        let totalBytes: UInt64
        let compressedBytes: UInt64
        let pressure: String
        let swapUsedBytes: UInt64
        let swapTotalBytes: UInt64
        let swapFreeBytes: UInt64
        let swapEncrypted: Bool
        let swapActivity: String
        let pageoutsPerSec: Double
        let swapoutsPerSec: Double
    }

    struct DiskStatus: Codable {
        let volumePath: String
        let volumeName: String
        let totalBytes: UInt64
        let availableBytes: UInt64
        let availableForImportantUsageBytes: UInt64
        let purgeableBytes: UInt64
        let health: String
    }

    struct DiagnosisStatus: Codable {
        let diskHealth: String
        let swapActivity: String
        let headroomRatio: Double?
        let isHeadroomTight: Bool
        let headline: String
        let detail: String
        let hint: String
    }

    struct ProcessInfoPayload: Codable {
        let pid: Int32
        let ppid: Int32
        let name: String
        let path: String
        let group: String
        let cpuPct: Double
        let rssBytes: UInt64
        let priority: Int32
        let isSlowed: Bool
        let isProtected: Bool
        /// `present`, `absent`, or `unknown` — the kernel controlling terminal.
        let controllingTerminal: String
        /// Why a hard cap must not SIGSTOP this process, or nil when the
        /// sampled policy allows it. The signal path re-reads the kernel.
        let hardCapRefusal: String?
    }

    struct StatusPayload: Codable {
        let schemaVersion: Int
        let timestamp: String
        let cpu: CPUStatus
        let gpu: GPUStatus
        let memory: MemoryStatus
        let disk: DiskStatus
        let diagnosis: DiagnosisStatus
        let slowedDownCount: Int
        let throttleStoreCount: Int
        let topProcesses: [ProcessInfoPayload]
    }

    struct ProtectedSkip: Codable, Equatable {
        let pid: Int32
        let name: String
        let reason: String
    }

    struct ThrottleTargetResult: Codable, Equatable {
        let pid: Int32
        let name: String
        let path: String
        let priorState: String
        let newState: String
        let changed: Bool
        let skippedReason: String?
    }

    struct ThrottlePayload: Codable {
        let schemaVersion: Int
        let action: String
        let target: String
        let pid: Int32
        let name: String
        let priorState: String
        let newState: String
        let changed: Bool
        let matchedCount: Int
        let protectedSkipped: [ProtectedSkip]
        let results: [ThrottleTargetResult]
    }

    struct ActiveBuildsPayload: Codable {
        let rustProcesses: [String]
        let xcodeProcesses: [String]
        let rustActive: Bool
        let xcodeActive: Bool
    }

    struct CleanupScanItemPayload: Codable {
        let category: String
        let title: String
        let paths: [String]
        let resolvedPaths: [String]
        let reclaimableBytes: UInt64
        let fileCount: Int
        let isEnabled: Bool
        let activeGuardWarning: String?
        let isAvailable: Bool
    }

    struct CleanupStdinCandidatePayload: Codable {
        let path: String
        let title: String
        let owner: String
        let detector: String
        let reclaimableBytes: UInt64
        let fileCount: Int
    }

    struct CleanupRejectedPayload: Codable, Equatable {
        let path: String
        let reason: String
    }

    struct CleanupExecutionPayload: Codable {
        let beforeFreeBytes: UInt64
        let afterFreeBytes: UInt64
        let measuredFreeDeltaBytes: Int64
        let measuredReclaimedBytes: UInt64
        let estimatedUnlinkedBytes: UInt64
        let deletedFiles: Int
        let errors: [String]
    }

    struct CleanupPayload: Codable {
        let schemaVersion: Int
        let mode: String
        let fromStdin: Bool
        let activeBuilds: ActiveBuildsPayload
        let totalReclaimableBytes: UInt64
        let totalSelectedBytes: UInt64
        let totalSelectedFiles: Int
        let items: [CleanupScanItemPayload]
        let stdinCandidates: [CleanupStdinCandidatePayload]
        let rejected: [CleanupRejectedPayload]
        let execution: CleanupExecutionPayload?
    }

    struct REPLSessionEntry: Codable, Equatable {
        let pid: Int32
        let name: String
        let path: String
        let startedAtSec: UInt64
        let startedAtUsec: UInt64
    }

    struct REPLUndoPayload: Codable {
        let schemaVersion: Int
        let action: String
        let restoredCount: Int
        let restoredPids: [Int32]
        let failedPids: [Int32]
    }

    struct REPLSessionPayload: Codable {
        let schemaVersion: Int
        let action: String
        let activeSlowedCount: Int
        let slowedInSession: [REPLSessionEntry]
    }

    // MARK: - Subcommand Entrypoint

    private static let subcommands: Set<String> = [
        "status", "slow", "unslow", "cap", "cleanup", "repl", "help", "--help", "-h"
    ]

    /// Returns `true` (and exits) if `args` invokes a headless CLI subcommand.
    /// Returns `false` if the app should launch normally as a GUI/menu-bar app.
    static func handleIfCLI(_ args: [String]) {
        guard args.count >= 2 else { return }
        let cmd = args[1]
        guard subcommands.contains(cmd) else { return }
        let code = run(args: Array(args.dropFirst()))
        Darwin.exit(code)
    }

    static func run(args: [String]) -> Int32 {
        guard let cmd = args.first else {
            printHelp()
            return 0
        }
        let rest = Array(args.dropFirst())
        let wantsJSON = rest.contains("--json")

        switch cmd {
        case "help", "--help", "-h":
            printHelp()
            return 0

        case "status":
            let limit = parseIntFlag("--limit", in: rest) ?? 10
            let sortByMem = parseStringFlag("--sort", in: rest) == "mem"
            let payload = collectStatus(limit: max(1, min(100, limit)), sortByMemory: sortByMem)
            if wantsJSON {
                printJSON(payload)
            } else {
                printHumanStatus(payload)
            }
            return 0

        case "slow":
            guard let target = firstPositional(in: rest) else {
                emitError("Missing <app-or-pid> target for 'slow'.", json: wantsJSON)
                return 1
            }
            return runThrottleCommand(target: target, slow: true, json: wantsJSON)

        case "unslow":
            guard let target = firstPositional(in: rest) else {
                emitError("Missing <app-or-pid> target for 'unslow'.", json: wantsJSON)
                return 1
            }
            return runThrottleCommand(target: target, slow: false, json: wantsJSON)

        case "cap":
            guard let target = firstPositional(in: rest) else {
                emitError("Missing <app-or-pid> target for 'cap'.", json: wantsJSON)
                return 1
            }
            return runCapReport(target: target, json: wantsJSON)

        case "cleanup":
            let dryRun = rest.contains("--dry-run") || !rest.contains("--apply")
            let fromStdin = rest.contains("--from-stdin")
            let stdinData: Data? = fromStdin ? readStdinCapped(limit: SystemIntegrations.maxScanBytes) : nil
            if fromStdin, (stdinData == nil || stdinData?.isEmpty == true) {
                emitError("No JSON data received on stdin for --from-stdin.", json: wantsJSON)
                return 1
            }
            let (payload, err) = runCleanupSync(dryRun: dryRun, fromStdin: fromStdin, stdinData: stdinData)
            if let err {
                emitError(err, json: wantsJSON)
                return 1
            }
            if let payload {
                if wantsJSON {
                    printJSON(payload)
                } else {
                    printHumanCleanup(payload)
                }
            }
            return 0

        case "repl":
            return runREPL(json: wantsJSON)

        default:
            emitError("Unknown subcommand '\(cmd)'. Run 'ProcessX --help' for usage.", json: wantsJSON)
            return 1
        }
    }

    // MARK: - Status Engine

    static func collectStatus(
        limit: Int = 10,
        sortByMemory: Bool = false,
        sampleIntervalMicros: useconds_t = 150_000,
        store: ThrottleStore = ThrottleStore()
    ) -> StatusPayload {
        let sampler = Sampler()
        _ = sampler.sample()
        let ticksA = SystemStats.hostCPUTicks()
        let memA = SystemStats.memory()

        usleep(sampleIntervalMicros)

        let procs = sampler.sample()
        let ticksB = SystemStats.hostCPUTicks()
        let elapsed = Double(sampleIntervalMicros) / 1_000_000.0
        let mem = SystemStats.memory(previous: memA, elapsedSeconds: elapsed)
        let disk = SystemStats.disk()
        let diagnosis = SystemStats.diagnose(memory: mem, disk: disk)
        let gpuUtil = SystemStats.gpuUtilization()

        var busyPct: Double? = nil
        if let a = ticksA, let b = ticksB {
            busyPct = SystemStats.busyShare(from: a, to: b)
        }

        var loadAvg = [Double](repeating: 0, count: 3)
        let gotLoad = getloadavg(&loadAvg, 3)

        let myUID = getuid()
        let selfPID = getpid()

        let sortedProcs: [ProcSample]
        if sortByMemory {
            sortedProcs = procs.sorted { $0.rss > $1.rss }
        } else {
            sortedProcs = procs.sorted { $0.cpuPct > $1.cpuPct }
        }

        let byPID = Dictionary(procs.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let top = sortedProcs.prefix(limit).map { p -> ProcessInfoPayload in
            let groupName = Grouping.appName(of: p.path) ?? p.name
            let isProtected = Policy.isInteractiveSessionBinary(p)
                || Policy.ineligibleReason(p, manual: true, myUID: myUID, selfPID: selfPID) != nil
            let refusal = Policy.capIneligibleReason(p, myUID: myUID, selfPID: selfPID, byPID: byPID)
            return ProcessInfoPayload(
                pid: p.pid,
                ppid: p.ppid,
                name: p.name,
                path: p.path,
                group: groupName,
                cpuPct: (p.cpuPct * 100).rounded() / 100,
                rssBytes: p.rss,
                priority: p.priority,
                isSlowed: p.priority <= Sampler.bgBand,
                isProtected: isProtected,
                controllingTerminal: Self.terminalLabel(p.controllingTerminal),
                hardCapRefusal: refusal
            )
        }

        let slowedCount = procs.filter { $0.priority <= Sampler.bgBand }.count
        let iso = ISO8601DateFormatter().string(from: Date())

        return StatusPayload(
            schemaVersion: schemaVersion,
            timestamp: iso,
            cpu: CPUStatus(
                cores: SystemStats.coreCount,
                busyPct: busyPct.map { ($0 * 100).rounded() / 100 },
                loadAvg1m: gotLoad >= 1 ? (loadAvg[0] * 100).rounded() / 100 : 0,
                loadAvg5m: gotLoad >= 2 ? (loadAvg[1] * 100).rounded() / 100 : 0,
                loadAvg15m: gotLoad >= 3 ? (loadAvg[2] * 100).rounded() / 100 : 0
            ),
            gpu: GPUStatus(deviceUtilizationPct: gpuUtil),
            memory: MemoryStatus(
                usedBytes: mem.used,
                totalBytes: mem.total,
                compressedBytes: mem.compressedBytes,
                pressure: mem.pressure,
                swapUsedBytes: mem.swapUsed,
                swapTotalBytes: mem.swapTotal,
                swapFreeBytes: mem.swapFree,
                swapEncrypted: mem.swapEncrypted,
                swapActivity: mem.swapActivity.rawValue,
                pageoutsPerSec: (mem.pageoutsPerSec * 100).rounded() / 100,
                swapoutsPerSec: (mem.swapoutsPerSec * 100).rounded() / 100
            ),
            disk: DiskStatus(
                volumePath: disk.volumePath,
                volumeName: disk.volumeName,
                totalBytes: disk.totalBytes,
                availableBytes: disk.availableBytes,
                availableForImportantUsageBytes: disk.availableForImportantUsageBytes,
                purgeableBytes: disk.purgeableBytes,
                health: disk.health.rawValue
            ),
            diagnosis: DiagnosisStatus(
                diskHealth: diagnosis.diskHealth.rawValue,
                swapActivity: diagnosis.swapActivity.rawValue,
                headroomRatio: diagnosis.headroomRatio,
                isHeadroomTight: diagnosis.isHeadroomTight,
                headline: diagnosis.headline,
                detail: diagnosis.detail,
                hint: diagnosis.hint
            ),
            slowedDownCount: slowedCount,
            throttleStoreCount: store.all.count,
            topProcesses: top
        )
    }

    // MARK: - Slow / Unslow Engine

    private static func runThrottleCommand(target: String, slow: Bool, json: Bool) -> Int32 {
        let store = ThrottleStore()
        let result = applyThrottle(target: target, slow: slow, store: store)
        switch result {
        case .success(let payload):
            if json {
                printJSON(payload)
            } else {
                printHumanThrottle(payload)
            }
            return 0
        case .failure(let err):
            emitError(err.message, json: json)
            return 1
        }
    }

    struct ThrottleError: Error {
        let message: String
    }

    static func applyThrottle(
        target: String,
        slow: Bool,
        store: ThrottleStore = ThrottleStore(),
        procsOverride: [ProcSample]? = nil
    ) -> Result<ThrottlePayload, ThrottleError> {
        let procs = procsOverride ?? Sampler().sample()
        let matches = resolveTargets(target, in: procs)
        guard !matches.isEmpty else {
            return .failure(ThrottleError(message: "No matching process found for '\(target)'."))
        }

        let myUID = getuid()
        let selfPID = getpid()
        var results: [ThrottleTargetResult] = []
        var protectedSkipped: [ProtectedSkip] = []

        for p in matches {
            let prior = p.priority <= Sampler.bgBand ? "background" : "normal"
            let displayName = Grouping.appName(of: p.path) ?? p.name

            if slow {
                if Policy.isInteractiveSessionBinary(p) {
                    let reason = "protected terminal or shell session"
                    protectedSkipped.append(ProtectedSkip(pid: p.pid, name: displayName, reason: reason))
                    results.append(ThrottleTargetResult(
                        pid: p.pid, name: displayName, path: p.path,
                        priorState: prior, newState: prior, changed: false, skippedReason: reason
                    ))
                    continue
                }
                if let why = Policy.ineligibleReason(p, manual: true, myUID: myUID, selfPID: selfPID) {
                    protectedSkipped.append(ProtectedSkip(pid: p.pid, name: displayName, reason: why))
                    results.append(ThrottleTargetResult(
                        pid: p.pid, name: displayName, path: p.path,
                        priorState: prior, newState: prior, changed: false, skippedReason: why
                    ))
                    continue
                }
                if prior == "background" {
                    results.append(ThrottleTargetResult(
                        pid: p.pid, name: displayName, path: p.path,
                        priorState: prior, newState: "background", changed: false, skippedReason: nil
                    ))
                    continue
                }
                let ok = Monitor.setBackgroundIfSameProcess(
                    p.pid, true, path: p.path, startedAtSec: p.startedAt, startedAtUsec: p.startedAtUsec
                )
                if ok {
                    store.add(ThrottleRecord(
                        pid: p.pid, path: p.path, name: displayName, origin: .manual,
                        at: Date(), startedAtSec: p.startedAt, startedAtUsec: p.startedAtUsec
                    ))
                    results.append(ThrottleTargetResult(
                        pid: p.pid, name: displayName, path: p.path,
                        priorState: prior, newState: "background", changed: true, skippedReason: nil
                    ))
                } else {
                    let reason = "kernel refused or process identity changed"
                    results.append(ThrottleTargetResult(
                        pid: p.pid, name: displayName, path: p.path,
                        priorState: prior, newState: prior, changed: false, skippedReason: reason
                    ))
                }
            } else {
                // unslow
                if let why = Policy.ineligibleReason(p, manual: true, myUID: myUID, selfPID: selfPID) {
                    protectedSkipped.append(ProtectedSkip(pid: p.pid, name: displayName, reason: why))
                    results.append(ThrottleTargetResult(
                        pid: p.pid, name: displayName, path: p.path,
                        priorState: prior, newState: prior, changed: false, skippedReason: why
                    ))
                    continue
                }
                let rec = store.record(p.pid)
                let path = rec?.path ?? p.path
                let sec = rec?.startedAtSec ?? p.startedAt
                let usec = rec?.startedAtUsec ?? p.startedAtUsec
                let ok = Monitor.setBackgroundIfSameProcess(
                    p.pid, false, path: path, startedAtSec: sec, startedAtUsec: usec
                )
                if rec != nil {
                    store.remove(p.pid)
                }
                let changed = ok && (prior == "background")
                results.append(ThrottleTargetResult(
                    pid: p.pid, name: displayName, path: p.path,
                    priorState: prior, newState: ok ? "normal" : prior,
                    changed: changed,
                    skippedReason: ok ? nil : "kernel refused or process identity changed"
                ))
            }
        }

        let primary = results.first!
        let anyChanged = results.contains { $0.changed }
        let payload = ThrottlePayload(
            schemaVersion: schemaVersion,
            action: slow ? "slow" : "unslow",
            target: target,
            pid: primary.pid,
            name: primary.name,
            priorState: primary.priorState,
            newState: primary.newState,
            changed: anyChanged,
            matchedCount: results.count,
            protectedSkipped: protectedSkipped,
            results: results
        )
        return .success(payload)
    }

    static func resolveTargets(_ query: String, in procs: [ProcSample]) -> [ProcSample] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if let pid = pid_t(trimmed), pid >= 0 {
            return procs.filter { $0.pid == pid }
        }
        let needle = trimmed.lowercased()
        return procs.filter { p in
            if p.name.lowercased() == needle { return true }
            if let app = Grouping.appName(of: p.path), app.lowercased() == needle { return true }
            let base = (p.path as NSString).lastPathComponent.lowercased()
            if base == needle { return true }
            return false
        }
    }

    // MARK: - Cleanup Engine

    struct StdinCandidateInput {
        let path: String
        let title: String
        let owner: String
        let detector: String
    }

    static func parseCleanupStdin(_ data: Data) -> [StdinCandidateInput]? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { return nil }

        var out: [StdinCandidateInput] = []
        if let dict = obj as? [String: Any] {
            if let findings = dict["findings"] as? [[String: Any]] {
                for f in findings {
                    guard let path = f["path"] as? String else { continue }
                    let title = (f["title"] as? String) ?? (path as NSString).lastPathComponent
                    let owner = (f["owner"] as? String) ?? (f["detector"] as? String) ?? "diskx"
                    let detector = (f["detector"] as? String) ?? ""
                    out.append(StdinCandidateInput(path: path, title: title, owner: owner, detector: detector))
                }
                return out
            }
            if let candidates = dict["candidates"] as? [[String: Any]] {
                for c in candidates {
                    guard let path = c["path"] as? String else { continue }
                    let title = (c["title"] as? String) ?? (path as NSString).lastPathComponent
                    let owner = (c["owner"] as? String) ?? "stdin"
                    let detector = (c["detector"] as? String) ?? ""
                    out.append(StdinCandidateInput(path: path, title: title, owner: owner, detector: detector))
                }
                return out
            }
            if let paths = dict["paths"] as? [String] {
                return paths.map {
                    StdinCandidateInput(path: $0, title: ($0 as NSString).lastPathComponent, owner: "stdin", detector: "")
                }
            }
            if let path = dict["path"] as? String {
                return [StdinCandidateInput(path: path, title: (path as NSString).lastPathComponent, owner: "stdin", detector: "")]
            }
            return nil
        }

        if let arr = obj as? [String] {
            return arr.map {
                StdinCandidateInput(path: $0, title: ($0 as NSString).lastPathComponent, owner: "stdin", detector: "")
            }
        }
        if let arr = obj as? [[String: Any]] {
            for c in arr {
                guard let path = c["path"] as? String else { continue }
                let title = (c["title"] as? String) ?? (path as NSString).lastPathComponent
                let owner = (c["owner"] as? String) ?? "stdin"
                let detector = (c["detector"] as? String) ?? ""
                out.append(StdinCandidateInput(path: path, title: title, owner: owner, detector: detector))
            }
            return out
        }
        return nil
    }

    private static func runCleanupSync(
        dryRun: Bool,
        fromStdin: Bool,
        stdinData: Data?,
        home: String = NSHomeDirectory()
    ) -> (CleanupPayload?, String?) {
        var resultPayload: CleanupPayload?
        var resultErr: String?
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            let (p, e) = await executeCleanup(
                dryRun: dryRun, fromStdin: fromStdin, stdinData: stdinData, home: home
            )
            resultPayload = p
            resultErr = e
            sem.signal()
        }
        sem.wait()
        return (resultPayload, resultErr)
    }

    static func executeCleanup(
        dryRun: Bool,
        fromStdin: Bool,
        stdinData: Data?,
        home: String = NSHomeDirectory()
    ) async -> (CleanupPayload?, String?) {
        let activeBuilds = DiskCleanupEngine.currentActiveBuilds()
        let buildsPayload = ActiveBuildsPayload(
            rustProcesses: activeBuilds.rustProcesses,
            xcodeProcesses: activeBuilds.xcodeProcesses,
            rustActive: activeBuilds.rustActive,
            xcodeActive: activeBuilds.xcodeActive
        )
        let mode = dryRun ? "dry-run" : "apply"

        if fromStdin {
            guard let stdinData, let inputs = parseCleanupStdin(stdinData) else {
                return (nil, "Failed to parse cleanup JSON from stdin.")
            }

            var accepted: [CleanupStdinCandidatePayload] = []
            var rejected: [CleanupRejectedPayload] = []
            var totalBytes: UInt64 = 0
            var totalFiles = 0

            for item in inputs {
                let expanded = expandTilde(item.path, home: home)
                if DiskCleanupEngine.isSymlink(expanded) {
                    rejected.append(CleanupRejectedPayload(path: item.path, reason: "symlink rejected"))
                    continue
                }
                guard DiskCleanupEngine.isPathAllowed(expanded, home: home) else {
                    rejected.append(CleanupRejectedPayload(path: item.path, reason: "blocked by DiskCleanup safety denylist"))
                    continue
                }
                let lower = expanded.lowercased()
                if activeBuilds.rustActive && lower.contains("incremental") && (lower.contains(".cargo") || lower.contains("target")) {
                    rejected.append(CleanupRejectedPayload(
                        path: item.path,
                        reason: "protected by active Rust build (\(activeBuilds.rustProcesses.joined(separator: ", ")))"
                    ))
                    continue
                }
                if activeBuilds.xcodeActive && (lower.contains("deriveddata") || lower.contains("coresimulator")) {
                    rejected.append(CleanupRejectedPayload(
                        path: item.path,
                        reason: "protected by active Xcode/Swift build (\(activeBuilds.xcodeProcesses.joined(separator: ", ")))"
                    ))
                    continue
                }

                let stats = DiskCleanupEngine.measureDirectory(atPath: expanded, home: home)
                totalBytes += stats.bytes
                totalFiles += stats.files
                accepted.append(CleanupStdinCandidatePayload(
                    path: expanded,
                    title: item.title,
                    owner: item.owner,
                    detector: item.detector,
                    reclaimableBytes: stats.bytes,
                    fileCount: stats.files
                ))
            }

            var executionPayload: CleanupExecutionPayload? = nil
            if !dryRun {
                let beforeFree = SystemStats.disk().availableBytes
                var deletedFiles = 0
                var estimatedUnlinked: UInt64 = 0
                var errors: [String] = []

                for cand in accepted {
                    let removed = DiskCleanupEngine.removeContentsSafely(atPath: cand.path, home: home)
                    deletedFiles += removed.files
                    estimatedUnlinked += removed.bytes
                    errors.append(contentsOf: removed.errors)
                }

                let afterFree = SystemStats.disk().availableBytes
                let exec = DiskCleanupEngine.summarize(
                    beforeFreeBytes: beforeFree,
                    afterFreeBytes: afterFree,
                    estimatedUnlinkedBytes: estimatedUnlinked,
                    deletedFiles: deletedFiles,
                    errors: errors
                )
                executionPayload = CleanupExecutionPayload(
                    beforeFreeBytes: exec.beforeFreeBytes,
                    afterFreeBytes: exec.afterFreeBytes,
                    measuredFreeDeltaBytes: exec.measuredFreeDeltaBytes,
                    measuredReclaimedBytes: exec.measuredReclaimedBytes,
                    estimatedUnlinkedBytes: exec.estimatedUnlinkedBytes,
                    deletedFiles: exec.deletedFiles,
                    errors: exec.errors
                )
            }

            return (CleanupPayload(
                schemaVersion: schemaVersion,
                mode: mode,
                fromStdin: true,
                activeBuilds: buildsPayload,
                totalReclaimableBytes: totalBytes,
                totalSelectedBytes: totalBytes,
                totalSelectedFiles: totalFiles,
                items: [],
                stdinCandidates: accepted,
                rejected: rejected,
                execution: executionPayload
            ), nil)
        }

        // Standard DiskCleanupEngine scan
        let scan = await DiskCleanupEngine.scan(home: home)
        let scanItems = scan.items.map { item in
            CleanupScanItemPayload(
                category: item.category.rawValue,
                title: item.title,
                paths: item.paths,
                resolvedPaths: item.resolvedPaths,
                reclaimableBytes: item.reclaimableBytes,
                fileCount: item.fileCount,
                isEnabled: item.isEnabled,
                activeGuardWarning: item.activeGuardWarning,
                isAvailable: item.isAvailable
            )
        }

        var executionPayload: CleanupExecutionPayload? = nil
        if !dryRun {
            let beforeFree = SystemStats.disk().availableBytes
            let exec = await DiskCleanupEngine.execute(items: scan.items, home: home, beforeFreeBytes: beforeFree)
            executionPayload = CleanupExecutionPayload(
                beforeFreeBytes: exec.beforeFreeBytes,
                afterFreeBytes: exec.afterFreeBytes,
                measuredFreeDeltaBytes: exec.measuredFreeDeltaBytes,
                measuredReclaimedBytes: exec.measuredReclaimedBytes,
                estimatedUnlinkedBytes: exec.estimatedUnlinkedBytes,
                deletedFiles: exec.deletedFiles,
                errors: exec.errors
            )
        }

        return (CleanupPayload(
            schemaVersion: schemaVersion,
            mode: mode,
            fromStdin: false,
            activeBuilds: ActiveBuildsPayload(
                rustProcesses: scan.activeBuilds.rustProcesses,
                xcodeProcesses: scan.activeBuilds.xcodeProcesses,
                rustActive: scan.activeBuilds.rustActive,
                xcodeActive: scan.activeBuilds.xcodeActive
            ),
            totalReclaimableBytes: scan.totalReclaimableBytes,
            totalSelectedBytes: scan.totalSelectedBytes,
            totalSelectedFiles: scan.totalSelectedFiles,
            items: scanItems,
            stdinCandidates: [],
            rejected: [],
            execution: executionPayload
        ), nil)
    }

    private static func expandTilde(_ raw: String, home: String) -> String {
        if raw == "~" { return home }
        if raw.hasPrefix("~/") {
            return (home as NSString).appendingPathComponent(String(raw.dropFirst(2)))
        }
        return raw
    }

    // MARK: - REPL

    final class REPLSession {
        private(set) var slowedEntries: [REPLSessionEntry] = []
        let store: ThrottleStore

        init(store: ThrottleStore = ThrottleStore()) {
            self.store = store
        }

        func recordSlowed(from payload: ThrottlePayload) {
            for r in payload.results where r.changed && r.newState == "background" {
                if !slowedEntries.contains(where: { $0.pid == r.pid }) {
                    let rec = store.record(r.pid)
                    slowedEntries.append(REPLSessionEntry(
                        pid: r.pid,
                        name: r.name,
                        path: r.path,
                        startedAtSec: rec?.startedAtSec ?? 0,
                        startedAtUsec: rec?.startedAtUsec ?? 0
                    ))
                }
            }
        }

        func undoAll() -> REPLUndoPayload {
            var restored: [Int32] = []
            var failed: [Int32] = []
            for entry in slowedEntries {
                let ok = Monitor.setBackgroundIfSameProcess(
                    entry.pid, false, path: entry.path,
                    startedAtSec: entry.startedAtSec, startedAtUsec: entry.startedAtUsec
                )
                store.remove(entry.pid)
                if ok {
                    restored.append(entry.pid)
                } else {
                    failed.append(entry.pid)
                }
            }
            slowedEntries.removeAll()
            return REPLUndoPayload(
                schemaVersion: schemaVersion,
                action: "undo",
                restoredCount: restored.count,
                restoredPids: restored,
                failedPids: failed
            )
        }

        func summary() -> REPLSessionPayload {
            REPLSessionPayload(
                schemaVersion: schemaVersion,
                action: "session",
                activeSlowedCount: slowedEntries.count,
                slowedInSession: slowedEntries
            )
        }
    }

    private static func runREPL(json: Bool) -> Int32 {
        let session = REPLSession()
        if !json {
            print("ProcessX REPL (type 'help', 'status', 'slow <target>', 'unslow <target>', 'cap <target>', 'cleanup', 'undo', 'session', 'quit')")
        }
        while let line = readLine() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let parts = trimmed.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard let cmd = parts.first?.lowercased() else { continue }
            let rest = Array(parts.dropFirst())

            switch cmd {
            case "quit", "exit":
                let summary = session.summary()
                if json {
                    printJSON(summary, compact: true)
                } else {
                    print("Session ended. Slowed processes tracked: \(summary.activeSlowedCount)")
                }
                return 0

            case "help":
                printJSON([
                    "commands": ["status", "slow <app-or-pid>", "unslow <app-or-pid>", "cap <app-or-pid>", "cleanup [--apply]", "undo", "session", "quit"]
                ], compact: true)

            case "status":
                let status = collectStatus(store: session.store)
                printJSON(status, compact: true)

            case "slow":
                guard let target = rest.first else {
                    printJSON(ErrorPayload(schemaVersion: schemaVersion, error: "Usage: slow <app-or-pid>"), compact: true)
                    continue
                }
                switch applyThrottle(target: target, slow: true, store: session.store) {
                case .success(let p):
                    session.recordSlowed(from: p)
                    printJSON(p, compact: true)
                case .failure(let e):
                    printJSON(ErrorPayload(schemaVersion: schemaVersion, error: e.message), compact: true)
                }

            case "cap":
                guard let target = rest.first else {
                    printJSON(ErrorPayload(schemaVersion: schemaVersion, error: "Usage: cap <app-or-pid>"), compact: true)
                    continue
                }
                guard let report = hardCapReport(target: target) else {
                    printJSON(ErrorPayload(schemaVersion: schemaVersion, error: "No matching process for cap target '\(target)'."), compact: true)
                    continue
                }
                printJSON(report, compact: true)

            case "unslow":
                guard let target = rest.first else {
                    printJSON(ErrorPayload(schemaVersion: schemaVersion, error: "Usage: unslow <app-or-pid>"), compact: true)
                    continue
                }
                switch applyThrottle(target: target, slow: false, store: session.store) {
                case .success(let p):
                    printJSON(p, compact: true)
                case .failure(let e):
                    printJSON(ErrorPayload(schemaVersion: schemaVersion, error: e.message), compact: true)
                }

            case "cleanup":
                let dryRun = rest.contains("--dry-run") || !rest.contains("--apply")
                let (payload, err) = runCleanupSync(dryRun: dryRun, fromStdin: false, stdinData: nil)
                if let err {
                    printJSON(ErrorPayload(schemaVersion: schemaVersion, error: err), compact: true)
                } else if let payload {
                    printJSON(payload, compact: true)
                }

            case "undo":
                printJSON(session.undoAll(), compact: true)

            case "session":
                printJSON(session.summary(), compact: true)

            default:
                printJSON(ErrorPayload(schemaVersion: schemaVersion, error: "Unknown command '\(cmd)'"), compact: true)
            }
        }
        return 0
    }

    // MARK: - Helpers & Output

    private static func readStdinCapped(limit: Int) -> Data {
        var data = Data()
        let handle = FileHandle.standardInput
        while data.count < limit {
            let chunk = handle.readData(ofLength: min(65536, limit - data.count))
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        return data
    }

    private static func firstPositional(in args: [String]) -> String? {
        var skipNext = false
        for a in args {
            if skipNext {
                skipNext = false
                continue
            }
            if a == "--limit" || a == "--sort" {
                skipNext = true
                continue
            }
            if a.hasPrefix("-") { continue }
            return a
        }
        return nil
    }

    private static func parseIntFlag(_ flag: String, in args: [String]) -> Int? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return Int(args[idx + 1])
    }

    private static func parseStringFlag(_ flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }

    private static func emitError(_ msg: String, json: Bool) {
        if json {
            printJSON(ErrorPayload(schemaVersion: schemaVersion, error: msg))
        } else {
            FileHandle.standardError.write(Data("error: \(msg)\n".utf8))
        }
    }

    static func encodeJSON<T: Encodable>(_ value: T, compact: Bool = false) -> Data? {
        let enc = JSONEncoder()
        enc.outputFormatting = compact ? [.sortedKeys] : [.prettyPrinted, .sortedKeys]
        return try? enc.encode(value)
    }

    private static func printJSON<T: Encodable>(_ value: T, compact: Bool = false) {
        if let data = encodeJSON(value, compact: compact),
           let str = String(data: data, encoding: .utf8) {
            print(str)
            fflush(stdout)
        }
    }

    private static func printHumanStatus(_ s: StatusPayload) {
        let cpuStr = s.cpu.busyPct.map { String(format: "%.1f%%", $0) } ?? "n/a"
        let gpuStr = s.gpu.deviceUtilizationPct.map { "\($0)%" } ?? "n/a"
        print("ProcessX Status (\(s.timestamp))")
        print("  CPU: \(cpuStr) across \(s.cpu.cores) cores (load \(s.cpu.loadAvg1m), \(s.cpu.loadAvg5m), \(s.cpu.loadAvg15m))")
        print("  GPU: \(gpuStr)")
        print("  Memory: \(SystemStats.formatSize(s.memory.usedBytes)) / \(SystemStats.formatSize(s.memory.totalBytes)) (\(s.memory.pressure)), swap \(SystemStats.formatSize(s.memory.swapUsedBytes)) (\(s.memory.swapActivity))")
        print("  Disk: \(SystemStats.formatSize(s.disk.availableBytes)) free / \(SystemStats.formatSize(s.disk.totalBytes)) (\(s.disk.health)), purgeable \(SystemStats.formatSize(s.disk.purgeableBytes))")
        print("  Slowed: \(s.slowedDownCount) in bgBand (\(s.throttleStoreCount) tracked by ProcessX)")
        print("  Top processes:")
        for p in s.topProcesses {
            let tag = p.isSlowed ? " [SLOW]" : (p.isProtected ? " [PROTECTED]" : "")
            print(String(format: "    %6d  %-24s  %6.1f%% CPU  %8s%@",
                         p.pid, (p.name as NSString).utf8String ?? "", p.cpuPct,
                         (SystemStats.formatSize(p.rssBytes) as NSString).utf8String ?? "", tag))
        }
    }

    private static func printHumanThrottle(_ p: ThrottlePayload) {
        print("\(p.action): \(p.name) (pid \(p.pid)) \(p.priorState) -> \(p.newState) [changed=\(p.changed)]")
        for skip in p.protectedSkipped {
            print("  skipped \(skip.name) (pid \(skip.pid)): \(skip.reason)")
        }
    }

    private static func printHumanCleanup(_ c: CleanupPayload) {
        print("ProcessX Cleanup [\(c.mode)] reclaimable=\(SystemStats.formatSize(c.totalReclaimableBytes)) files=\(c.totalSelectedFiles)")
        for item in c.items {
            print("  - \(item.title): \(SystemStats.formatSize(item.reclaimableBytes)) (\(item.fileCount) files)\(item.activeGuardWarning.map { " [\($0)]" } ?? "")")
        }
        for cand in c.stdinCandidates {
            print("  - \(cand.path): \(SystemStats.formatSize(cand.reclaimableBytes)) (\(cand.fileCount) files)")
        }
        for rej in c.rejected {
            print("  ! rejected \(rej.path): \(rej.reason)")
        }
        if let ex = c.execution {
            print("  Executed: deleted=\(ex.deletedFiles) files, measuredReclaimed=\(SystemStats.formatSize(ex.measuredReclaimedBytes)), estimatedUnlinked=\(SystemStats.formatSize(ex.estimatedUnlinkedBytes))")
        }
    }

    struct HardCapTargetReport: Codable, Equatable {
        let pid: Int32
        let name: String
        let path: String
        let controllingTerminal: String
        let refused: Bool
        let reason: String?
        let offerSlowDown: Bool
        /// The CLI never sends SIGSTOP or SIGCONT. The app's duty cycle is the
        /// only hard-cap path, and it uses this same gate.
        let signaled: Bool
    }

    struct HardCapReport: Codable {
        let schemaVersion: Int
        let action: String
        let target: String
        let applied: Bool
        let signaled: Bool
        let results: [HardCapTargetReport]
    }

    /// Live hard-cap decision for one sampled process. The kernel read wins
    /// over the sample when they disagree, and unknown refuses.
    static func hardCapTargetReport(_ p: ProcSample, byPID: [pid_t: ProcSample]) -> HardCapTargetReport {
        let myUID = getuid()
        let selfPID = getpid()
        let live = ControllingTerminal.decision(pid: p.pid, path: p.path,
                                                startedAtSec: p.startedAt, startedAtUsec: p.startedAtUsec)
        let offer = Policy.slowDownIsSafe(p, myUID: myUID, selfPID: selfPID)
        let sampled = Policy.capIneligibleReason(p, myUID: myUID, selfPID: selfPID, byPID: byPID)
        let reason: String?
        switch live {
        case .allow:
            reason = sampled
        case .refuseTerminal:
            reason = ControllingTerminal.explanation(state: .present, offerSlowDown: offer)
                ?? sampled
        case .refuseUnknown:
            reason = ControllingTerminal.explanation(state: .unknown, offerSlowDown: offer)
                ?? sampled
                ?? "its controlling terminal could not be confirmed, so a hard cap stays off"
        case .refuseIdentity:
            reason = sampled
                ?? "that pid no longer names the same process, so nothing was signalled"
        }
        let label: String
        switch live {
        case .allow: label = terminalLabel(p.controllingTerminal)
        case .refuseTerminal: label = "present"
        case .refuseUnknown: label = "unknown"
        case .refuseIdentity: label = "unknown"
        }
        return HardCapTargetReport(
            pid: p.pid, name: p.name, path: p.path,
            controllingTerminal: label,
            refused: reason != nil,
            reason: reason,
            offerSlowDown: offer && (reason?.contains("Slow Down") == true),
            signaled: false
        )
    }

    static func hardCapReport(target: String) -> HardCapReport? {
        let sampler = Sampler()
        let procs = sampler.sample()
        let matches = resolveTargets(target, in: procs)
        guard !matches.isEmpty else { return nil }
        let byPID = Dictionary(procs.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        return HardCapReport(
            schemaVersion: schemaVersion,
            action: "cap",
            target: target,
            applied: false,
            signaled: false,
            results: matches.map { hardCapTargetReport($0, byPID: byPID) }
        )
    }

    private static func runCapReport(target: String, json: Bool) -> Int32 {
        guard let report = hardCapReport(target: target) else {
            emitError("No matching process for cap target '\(target)'.", json: json)
            return 1
        }
        if json {
            printJSON(report)
        } else {
            for row in report.results {
                if let reason = row.reason {
                    print("Can't cap \(row.name) (\(row.pid)) — \(reason)")
                } else {
                    print("\(row.name) (\(row.pid)) has no controlling terminal and may be capped from the ProcessX window. The CLI does not send signals.")
                }
            }
        }
        return report.results.contains { $0.refused } ? 1 : 0
    }

    private static func terminalLabel(_ state: ControllingTerminal.State) -> String {
        switch state {
        case .present: return "present"
        case .absent: return "absent"
        case .unknown: return "unknown"
        }
    }

    private static func printHelp() {
        print("""
        ProcessX CLI (headless --json agent interface)

        Usage:
          ProcessX status [--json] [--limit N] [--sort cpu|mem]
          ProcessX slow <app-or-pid> [--json]
          ProcessX unslow <app-or-pid> [--json]
          ProcessX cap <app-or-pid> [--json]
          ProcessX cleanup [--dry-run] [--apply] [--from-stdin] [--json]
          ProcessX repl [--json]
          ProcessX --selftest | --selfcost | --help

        cap reports the hard-cap gate and never sends SIGSTOP or SIGCONT.
        A process with a controlling terminal is refused. Slow Down remains
        the CLI's throttle (`slow`) when that is safe.
        """)
    }
}
