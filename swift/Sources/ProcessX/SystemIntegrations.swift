import AppKit
import Foundation

/// 1-click integrations with sibling Avanti Group AI tools:
/// - DiskX (`dev.honato.diskx` / `/Applications/DiskX.app`)
/// - ASYS (`com.avantigroupai.agentic-sysadmin.app` / `/Applications/AgenticSysadmin.app` + `asys` CLI)
enum SystemIntegrations {
    static let diskXBundleID = "dev.honato.diskx"
    static let diskXFallbackPath = "/Applications/DiskX.app"
    static let diskXInstallURL = URL(string: "https://avantigroup.ai")!

    static let asysBundleID = "com.avantigroupai.agentic-sysadmin.app"
    static let asysFallbackPath = "/Applications/AgenticSysadmin.app"

    struct AsysFinding: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let path: String
        let owner: String
        let detector: String
        let bytes: UInt64
        let reclaimableBytes: UInt64
        let suggestion: String
    }

    struct AsysScanOutput: Equatable, Sendable {
        let findings: [AsysFinding]
        let elapsedSecs: Double
        let errorMessage: String?

        var isEmpty: Bool { findings.isEmpty }
    }

    // MARK: - App Bundle Resolution & Launch

    static func resolveAppURL(
        bundleID: String,
        fallbackPath: String,
        workspaceLookup: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> URL? {
        if let url = workspaceLookup(bundleID), fileExists(url.path) {
            return url
        }
        if fileExists(fallbackPath) {
            return URL(fileURLWithPath: fallbackPath)
        }
        return nil
    }

    /// For display. The menu's disk strip shows these on every refresh, and each
    /// resolution is a LaunchServices lookup plus file checks — syscalls and XPC
    /// every two seconds for an answer that changes only when an app is installed
    /// or removed. Cached for `appURLCacheTTL`; the open actions resolve afresh.
    static var diskXAppURL: URL? { cachedAppURL(bundleID: diskXBundleID, fallbackPath: diskXFallbackPath) }

    static var asysAppURL: URL? { cachedAppURL(bundleID: asysBundleID, fallbackPath: asysFallbackPath) }

    static let appURLCacheTTL: TimeInterval = 30
    private static let appURLLock = NSLock()
    nonisolated(unsafe) private static var appURLCache: [String: (url: URL?, at: Date)] = [:]

    static func cachedAppURL(bundleID: String, fallbackPath: String, now: Date = Date()) -> URL? {
        appURLLock.lock()
        defer { appURLLock.unlock() }
        if let hit = appURLCache[bundleID], now.timeIntervalSince(hit.at) < appURLCacheTTL { return hit.url }
        let url = resolveAppURL(bundleID: bundleID, fallbackPath: fallbackPath)
        appURLCache[bundleID] = (url, now)
        return url
    }

    @MainActor
    static func openDiskX() {
        if let url = resolveAppURL(bundleID: diskXBundleID, fallbackPath: diskXFallbackPath) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(diskXInstallURL)
        }
    }

    @MainActor
    static func openASYS() {
        guard let url = resolveAppURL(bundleID: asysBundleID, fallbackPath: asysFallbackPath) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: - ASYS CLI Discovery & Read-Only Scan

    /// `asys` only under `/opt/homebrew/bin` or `/usr/local/bin`. Not `PATH`, not `~/.local/bin`.
    static func findAsysCLI(
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        DiskCleanupEngine.trustedExecutable(named: "asys", isExecutable: isExecutable)
    }

    static func parseAsysDevScanJSON(_ data: Data) -> AsysScanOutput? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawFindings = root["findings"] as? [[String: Any]] else {
            return nil
        }

        let elapsed = (root["elapsed_secs"] as? NSNumber)?.doubleValue ?? 0
        var parsed: [AsysFinding] = []
        for (idx, item) in rawFindings.enumerated() {
            guard let path = item["path"] as? String else { continue }
            let title = (item["title"] as? String) ?? (path as NSString).lastPathComponent
            let owner = (item["owner"] as? String) ?? (item["detector"] as? String) ?? "unknown"
            let detector = (item["detector"] as? String) ?? ""
            let bytes = (item["bytes"] as? NSNumber)?.uint64Value ?? 0
            let reclaimable = (item["reclaimable_bytes"] as? NSNumber)?.uint64Value ?? bytes
            let suggestion = (item["suggestion"] as? String) ?? ""
            parsed.append(AsysFinding(
                id: "\(idx):\(detector):\(path)",
                title: title,
                path: path,
                owner: owner,
                detector: detector,
                bytes: bytes,
                reclaimableBytes: reclaimable,
                suggestion: suggestion
            ))
        }
        parsed.sort { $0.reclaimableBytes > $1.reclaimableBytes }
        return AsysScanOutput(findings: parsed, elapsedSecs: elapsed, errorMessage: nil)
    }

    static func runAsysDevScan(timeoutSeconds: TimeInterval = 18) async -> AsysScanOutput {
        guard let cli = findAsysCLI() else {
            return AsysScanOutput(findings: [], elapsedSecs: 0, errorMessage: "asys CLI not installed on this Mac.")
        }

        return await Task.detached(priority: .utility) {
            runAsysDevScanSync(cli: cli, timeoutSeconds: timeoutSeconds)
        }.value
    }

    private static func runAsysDevScanSync(cli: String, timeoutSeconds: TimeInterval) -> AsysScanOutput {
        runDevScanSync(executable: cli,
                       arguments: ["dev-scan", "--json", "--no-probes", "--budget-secs", "12"],
                       timeoutSeconds: timeoutSeconds)
    }

    /// Both pipes are capped. A hostile or runaway scanner must not pin an
    /// unbounded `Data` on the utility queue. 8 MiB is far above a real dev-scan
    /// (the self-test fixture is ~200 KB) and far below "fill the machine".
    static let maxScanBytes = 8 * 1024 * 1024

    /// Run a dev-scan style command and parse its JSON.
    ///
    /// Both pipes are drained on their own threads *while* the child runs. Waiting
    /// for exit first and reading afterwards deadlocks as soon as the child writes
    /// more than the pipe buffer (16–64 KiB): it blocks in write(2), we block on
    /// its exit, and the scan "times out" with a misleading message.
    ///
    /// On timeout the child is SIGTERM'd, then SIGKILL'd if it is still alive,
    /// and both read ends are closed so the drainers unblock. Output past
    /// `maxScanBytes` is the same kind of failure: the partial JSON is not parsed.
    static func runDevScanSync(executable: String, arguments: [String],
                               timeoutSeconds: TimeInterval) -> AsysScanOutput {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let gate = ScanStopGate()
        proc.terminationHandler = { _ in gate.signal("exit") }

        do {
            try proc.run()
        } catch {
            return AsysScanOutput(findings: [], elapsedSecs: 0, errorMessage: "Failed to launch asys: \(error.localizedDescription)")
        }

        let out = ScanPipeBox(), err = ScanPipeBox()
        let drained = DispatchGroup()
        let outHandle = outPipe.fileHandleForReading
        let errHandle = errPipe.fileHandleForReading
        for (handle, box) in [(outHandle, out), (errHandle, err)] {
            drained.enter()
            DispatchQueue.global(qos: .utility).async {
                drainCapped(handle, into: box, gate: gate, limit: maxScanBytes)
                drained.leave()
            }
        }

        let deadline = Date().addingTimeInterval(max(0.05, timeoutSeconds))
        let handles = [outHandle, errHandle]
        if !gate.wait(timeout: .now() + max(0.05, deadline.timeIntervalSinceNow)) {
            stopScanProcess(proc, handles: handles, drained: drained)
            return AsysScanOutput(findings: [], elapsedSecs: timeoutSeconds,
                                 errorMessage: "asys dev-scan timed out after \(Int(timeoutSeconds))s.")
        }
        if gate.kind == "truncated" || out.truncated || err.truncated {
            stopScanProcess(proc, handles: handles, drained: drained)
            return AsysScanOutput(findings: [], elapsedSecs: 0,
                                 errorMessage: "asys dev-scan output exceeded 8 MiB.")
        }
        // A grandchild that inherited the pipe can hold it open past the exit;
        // honour the caller's remaining timeout budget (capped at 5s) rather than
        // stalling past `timeoutSeconds`. Closing our read ends unblocks drainers.
        let drainBudget = max(0.05, min(5.0, deadline.timeIntervalSinceNow))
        if drained.wait(timeout: .now() + drainBudget) == .timedOut {
            stopScanProcess(proc, handles: handles, drained: drained)
            return AsysScanOutput(findings: [], elapsedSecs: 0, errorMessage: "asys dev-scan output did not close.")
        }
        let outSnap = out.snapshot()
        let errSnap = err.snapshot()
        if outSnap.truncated || errSnap.truncated {
            return AsysScanOutput(findings: [], elapsedSecs: 0,
                                 errorMessage: "asys dev-scan output exceeded 8 MiB.")
        }

        if let parsed = parseAsysDevScanJSON(outSnap.data) {
            return parsed
        }
        let errStr = String(data: errSnap.data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let msg = errStr.isEmpty ? "Could not parse asys dev-scan output." : errStr
        return AsysScanOutput(findings: [], elapsedSecs: 0, errorMessage: msg)
    }

    /// Read until EOF or `limit` via Swift's throwing `read(upToCount:)` (never
    /// ObjC `readData(ofLength:)`, which raises an uncatchable `NSException` on
    /// `EBADF` if a timed-out reader's handle is closed). One extra byte past the
    /// limit marks the pipe truncated so a scan ending right on the cap parses.
    private static func drainCapped(_ handle: FileHandle, into box: ScanPipeBox,
                                    gate: ScanStopGate, limit: Int) {
        var total = 0
        while total < limit {
            guard let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty else { return }
            let room = limit - total
            if chunk.count > room {
                box.append(Data(chunk.prefix(room)))
                box.markTruncated()
                gate.signal("truncated")
                return
            }
            box.append(chunk)
            total += chunk.count
        }
        if total >= limit {
            if let extra = try? handle.read(upToCount: 1), !extra.isEmpty {
                box.markTruncated()
                gate.signal("truncated")
            }
        }
    }

    /// SIGTERM, then SIGKILL if the child ignores it, then close the read ends
    /// so a blocked `read` returns. The drain group is waited so this function
    /// does not leave a utility thread stuck in a pipe.
    private static func stopScanProcess(_ proc: Process, handles: [FileHandle], drained: DispatchGroup) {
        if proc.isRunning {
            proc.terminate()
            let termDeadline = Date().addingTimeInterval(0.4)
            while proc.isRunning && Date() < termDeadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if proc.isRunning {
                _ = kill(proc.processIdentifier, SIGKILL)
                let killDeadline = Date().addingTimeInterval(0.5)
                while proc.isRunning && Date() < killDeadline {
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
        }
        for handle in handles {
            try? handle.close()
        }
        _ = drained.wait(timeout: .now() + 2)
    }
}

/// First signal wins: process exit, or a reader that crossed the byte cap.
private final class ScanStopGate: @unchecked Sendable {
    private let lock = NSLock()
    private let sem = DispatchSemaphore(value: 0)
    private var fired = false
    private(set) var kind = "none"

    func signal(_ kind: String) {
        lock.lock()
        let first = !fired
        if first {
            fired = true
            self.kind = kind
        }
        lock.unlock()
        if first { sem.signal() }
    }

    func wait(timeout: DispatchTime) -> Bool {
        sem.wait(timeout: timeout) == .success
    }
}

private final class ScanPipeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()
    private var isTruncated = false

    var truncated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isTruncated
    }

    func append(_ chunk: Data) {
        lock.lock()
        storage.append(chunk)
        lock.unlock()
    }

    func markTruncated() {
        lock.lock()
        isTruncated = true
        lock.unlock()
    }

    func snapshot() -> (data: Data, truncated: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (storage, isTruncated)
    }
}
