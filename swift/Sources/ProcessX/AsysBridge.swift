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
    struct ActiveCap: Equatable {
        let label: String
        let stage: String
        let cpuPct: Double
        let since: Date
        let pids: [pid_t]
    }

    private static var asysStateDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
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

        // Read held pids from cap-active.json
        var heldByLabel: [String: [pid_t]] = [:]
        if let activeData = try? Data(contentsOf: activeURL),
           let activeObj = try? JSONSerialization.jsonObject(with: activeData) as? [String: Any],
           let held = activeObj["held"] as? [[String: Any]] {
            for item in held {
                guard let label = item["label"] as? String,
                      let id = item["id"] as? [String: Any],
                      let pid = id["pid"] as? pid_t, pid > 0 else { continue }
                heldByLabel[label, default: []].append(pid)
            }
        }

        var result: [String: ActiveCap] = [:]
        if let groups = statusObj["groups"] as? [[String: Any]] {
            for g in groups {
                guard let label = g["label"] as? String else { continue }
                let stage = g["stage"] as? String ?? "capped"
                let cpuPct = g["cpu_pct"] as? Double ?? 0.0
                let sinceSec = g["since"] as? Double ?? Date().timeIntervalSince1970
                let pids = heldByLabel[label] ?? (g["pids"] as? [pid_t] ?? [])
                let cap = ActiveCap(
                    label: label,
                    stage: stage,
                    cpuPct: cpuPct,
                    since: Date(timeIntervalSince1970: sinceSec),
                    pids: pids
                )
                result[label.lowercased()] = cap
            }
        }
        return result
    }

    /// Uncap an app in asys:
    /// 1. SIGCONT target pids immediately.
    /// 2. Write hold-off to `cap-control.json`.
    /// 3. Run CLI `agentic-sysadmin cap release --app <label>`.
    static func uncap(label: String, pids: [pid_t]) {
        // Step 1: Send SIGCONT immediately
        for pid in pids where pid > 0 {
            _ = kill(pid, SIGCONT)
        }

        // Step 2: Update cap-control.json with 30-minute hold-off (1800s)
        let now = Date().timeIntervalSince1970
        let until = now + 1800.0
        updateCapControl(label: label, until: until)

        // Step 3: Run CLI if available
        invokeAsysRelease(label: label)
    }

    /// Uncap all apps in asys.
    static func uncapAll(activeCaps: [ActiveCap]) {
        for cap in activeCaps {
            for pid in cap.pids where pid > 0 {
                _ = kill(pid, SIGCONT)
            }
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
            "\(NSHomeDirectory())/.cargo/bin/agentic-sysadmin"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func invokeAsysRelease(label: String) {
        guard let bin = findAsysBinary() else { return }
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
