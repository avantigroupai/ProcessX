import Darwin
import Foundation

/// Bridge to `agentic-sysadmin` (asys) capping daemon.
///
/// Enables bidirectional visibility and 1-click uncap:
/// - Detects if an app/group is currently capped by asys (`cap-status.json` and `cap-active.json`).
/// - When uncap is clicked in ProcessX:
///   1. Immediately sends SIGCONT to all held processes of that group for instant response.
///   2. Records an uncap hold-off in `cap-control.json` (`apps_released_until[label] = now + 1800`) so asys does not re-cap it immediately.
///   3. Runs `agentic-sysadmin cap release --app <label>` in background if the CLI binary exists.
enum AsysBridge {
    /// Identity captured with `proc_pidpath` and `pbi_start_tvsec` / `pbi_start_tvusec`
    /// at the moment `cap-active.json` is read. `SIGCONT` is sent only if
    /// `isSameProcess` still matches this snapshot.
    struct HeldProcess: Equatable {
        let pid: pid_t
        let path: String
        let startedAtSec: UInt64
        let startedAtUsec: UInt64
    }

    struct ActiveCap: Equatable {
        let label: String
        let stage: String
        let cpuPct: Double
        let since: Date
        let held: [HeldProcess]

        var pids: [pid_t] { held.map(\.pid) }
    }

    /// Exact-match label safe to pass as `--app`. Rejects empty strings and
    /// anything that could be read as a flag (`--yes`).
    static func isSafeLabel(_ label: String) -> Bool {
        let bytes = Array(label.utf8)
        guard (1...128).contains(bytes.count) else { return false }
        func isAlnum(_ b: UInt8) -> Bool {
            (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
        }
        guard isAlnum(bytes[0]) else { return false }
        for b in bytes.dropFirst() {
            if isAlnum(b) || b == 32 || b == 46 || b == 95 || b == 45 { continue }
            return false
        }
        return true
    }

    /// Case-insensitive exact label match. A label of `c` does not match `Google Chrome`.
    static func cap(named name: String, in caps: [String: ActiveCap]) -> ActiveCap? {
        guard isSafeLabel(name) else { return nil }
        let key = name.lowercased()
        guard let found = caps[key], found.label.lowercased() == key, isSafeLabel(found.label) else {
            return nil
        }
        return found
    }

    /// Self-test hook: read and write asys state here instead of the real
    /// `~/Library/Application Support/agentic-sysadmin`. Production leaves it nil.
    nonisolated(unsafe) static var stateDirOverride: URL?

    private static var asysStateDir: URL {
        if let o = stateDirOverride { return o }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("agentic-sysadmin", isDirectory: true)
    }

    private static var statusURL: URL { asysStateDir.appendingPathComponent("cap-status.json") }
    private static var activeURL: URL { asysStateDir.appendingPathComponent("cap-active.json") }
    private static var controlURL: URL { asysStateDir.appendingPathComponent("cap-control.json") }

    /// Read active caps currently held by asys.
    /// Returns dictionary keyed by lowercased app/group label for fast lookup.
    static func readActiveCaps() -> [String: ActiveCap] {
        guard let statusData = try? Data(contentsOf: statusURL),
              let statusObj = try? JSONSerialization.jsonObject(with: statusData) as? [String: Any],
              let ownerPid = statusObj["owner_pid"] as? pid_t, ownerPid > 0,
              kill(ownerPid, 0) == 0 else {
            return [:]
        }

        // Check freshness: if updated is older than 90s, asys is either stopped or hung
        if let updated = statusObj["updated"] as? Double {
            let now = Date().timeIntervalSince1970
            if now - updated > 90 { return [:] }
        }

        // Read held pids from cap-active.json and snapshot identity now.
        var heldByLabel: [String: [HeldProcess]] = [:]
        if let activeData = try? Data(contentsOf: activeURL),
           let activeObj = try? JSONSerialization.jsonObject(with: activeData) as? [String: Any],
           let held = activeObj["held"] as? [[String: Any]] {
            for item in held {
                guard let label = item["label"] as? String, isSafeLabel(label),
                      let id = item["id"] as? [String: Any],
                      let pid = jsonPid(id["pid"]),
                      let snap = snapshotHeld(pid) else { continue }
                heldByLabel[label, default: []].append(snap)
            }
        }

        var result: [String: ActiveCap] = [:]
        if let groups = statusObj["groups"] as? [[String: Any]] {
            for g in groups {
                guard let label = g["label"] as? String, isSafeLabel(label) else { continue }
                let stage = g["stage"] as? String ?? "capped"
                let cpuPct = g["cpu_pct"] as? Double ?? 0.0
                let sinceSec = g["since"] as? Double ?? Date().timeIntervalSince1970
                let held: [HeldProcess]
                if let snapped = heldByLabel[label] {
                    held = snapped
                } else {
                    held = jsonPids(g["pids"]).compactMap { snapshotHeld($0) }
                }
                let cap = ActiveCap(
                    label: label,
                    stage: stage,
                    cpuPct: cpuPct,
                    since: Date(timeIntervalSince1970: sinceSec),
                    held: held
                )
                result[label.lowercased()] = cap
            }
        }
        return result
    }

    /// Uncap an app in asys:
    /// 1. SIGCONT only pids that still match the recorded identity.
    /// 2. Write hold-off to `cap-control.json`.
    /// 3. Run CLI `agentic-sysadmin cap release --app <label>` after label validation.
    static func uncap(label: String, held: [HeldProcess]) {
        guard isSafeLabel(label) else { return }
        resumeIfSame(held)

        let now = Date().timeIntervalSince1970
        let until = now + 1800.0
        updateCapControl(label: label, until: until)
        invokeAsysRelease(label: label)
    }

    /// Uncap all apps in asys.
    static func uncapAll(activeCaps: [ActiveCap]) {
        for cap in activeCaps where isSafeLabel(cap.label) {
            resumeIfSame(cap.held)
        }
        let now = Date().timeIntervalSince1970
        let until = now + 1800.0
        updateCapControlReleaseAll(until: until)
        invokeAsysReleaseAll()
    }

    private static func updateCapControl(label: String, until: Double) {
        var ctl: [String: Any] = [:]
        if let data = try? Data(contentsOf: controlURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            ctl = obj
        }
        var released = ctl["apps_released_until"] as? [String: Double] ?? [:]
        released[label] = until
        ctl["apps_released_until"] = released

        if let outData = try? JSONSerialization.data(withJSONObject: ctl, options: [.prettyPrinted]) {
            try? FileManager.default.createDirectory(at: asysStateDir, withIntermediateDirectories: true)
            try? outData.write(to: controlURL, options: .atomic)
        }
    }

    private static func updateCapControlReleaseAll(until: Double) {
        var ctl: [String: Any] = [:]
        if let data = try? Data(contentsOf: controlURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            ctl = obj
        }
        ctl["released_until"] = until
        if let outData = try? JSONSerialization.data(withJSONObject: ctl, options: [.prettyPrinted]) {
            try? FileManager.default.createDirectory(at: asysStateDir, withIntermediateDirectories: true)
            try? outData.write(to: controlURL, options: .atomic)
        }
    }

    private static func findAsysBinary() -> String? {
        let candidates = [
            "/Applications/AgenticSysadmin.app/Contents/Resources/bin/agentic-sysadmin",
            "/opt/homebrew/bin/agentic-sysadmin",
            "/usr/local/bin/agentic-sysadmin",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// `SIGCONT` each held pid only when `proc_pidpath` and the kernel start time
    /// still match the snapshot taken while reading `cap-active.json`.
    @discardableResult
    static func resumeIfSame(_ held: [HeldProcess]) -> Int {
        var resumed = 0
        for h in held {
            guard isSameProcess(h.pid, path: h.path, startedAtSec: h.startedAtSec, startedAtUsec: h.startedAtUsec) else {
                continue
            }
            if kill(h.pid, SIGCONT) == 0 { resumed += 1 }
        }
        return resumed
    }

    private static func snapshotHeld(_ pid: pid_t) -> HeldProcess? {
        guard pid > 0, let path = executablePath(of: pid), !path.isEmpty,
              let info = processBSDInfo(of: pid) else { return nil }
        let sec = UInt64(info.pbi_start_tvsec)
        let usec = UInt64(info.pbi_start_tvusec)
        guard sec > 0 else { return nil }
        return HeldProcess(pid: pid, path: path, startedAtSec: sec, startedAtUsec: usec)
    }

    private static func jsonPid(_ value: Any?) -> pid_t? {
        let n: Int64
        if let num = value as? NSNumber {
            n = num.int64Value
        } else if let i = value as? Int {
            n = Int64(i)
        } else {
            return nil
        }
        guard n > 0, n <= Int64(Int32.max) else { return nil }
        return pid_t(n)
    }

    private static func jsonPids(_ value: Any?) -> [pid_t] {
        guard let array = value as? [Any] else { return [] }
        return array.compactMap { jsonPid($0) }
    }

    private static func invokeAsysRelease(label: String) {
        guard isSafeLabel(label), let bin = findAsysBinary() else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: bin)
            p.arguments = ["cap", "release", "--app", label, "--minutes", "30"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
        }
    }

    private static func invokeAsysReleaseAll() {
        guard let bin = findAsysBinary() else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: bin)
            p.arguments = ["cap", "release", "--minutes", "30", "--yes"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
        }
    }
}
