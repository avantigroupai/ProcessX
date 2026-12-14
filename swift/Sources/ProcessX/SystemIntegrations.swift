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

    static var diskXAppURL: URL? {
        resolveAppURL(bundleID: diskXBundleID, fallbackPath: diskXFallbackPath)
    }

    static var asysAppURL: URL? {
        resolveAppURL(bundleID: asysBundleID, fallbackPath: asysFallbackPath)
    }

    @MainActor
    static func openDiskX() {
        if let url = diskXAppURL {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(diskXInstallURL)
        }
    }

    @MainActor
    static func openASYS() {
        guard let url = asysAppURL else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: - ASYS CLI Discovery & Read-Only Scan

    static func findAsysCLI(
        home: String = NSHomeDirectory(),
        pathEnv: String? = ProcessInfo.processInfo.environment["PATH"],
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        let fixedCandidates = [
            "\(home)/.local/bin/asys",
            "/opt/homebrew/bin/asys",
            "/usr/local/bin/asys",
        ]
        if let hit = fixedCandidates.first(where: isExecutable) {
            return hit
        }
        if let pathEnv {
            for dir in pathEnv.split(separator: ":") {
                let candidate = "\(dir)/asys"
                if isExecutable(candidate) {
                    return candidate
                }
            }
        }
        return nil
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
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: cli)
        proc.arguments = ["dev-scan", "--json", "--no-probes", "--budget-secs", "12"]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let done = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in done.signal() }

        do {
            try proc.run()
        } catch {
            return AsysScanOutput(findings: [], elapsedSecs: 0, errorMessage: "Failed to launch asys: \(error.localizedDescription)")
        }

        if done.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            proc.terminate()
            return AsysScanOutput(findings: [], elapsedSecs: timeoutSeconds, errorMessage: "asys dev-scan timed out after \(Int(timeoutSeconds))s.")
        }

        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        if let parsed = parseAsysDevScanJSON(data) {
            return parsed
        }
        let errStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let msg = errStr.isEmpty ? "Could not parse asys dev-scan output." : errStr
        return AsysScanOutput(findings: [], elapsedSecs: 0, errorMessage: msg)
    }
}
