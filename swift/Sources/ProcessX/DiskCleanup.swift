import Darwin
import Foundation

/// Safe, non-blocking Emergency Disk Cleanup engine.
///
/// Design invariants:
/// - Dry-run scan always runs off the main actor (`Task.detached`) before any deletion.
/// - Every candidate path and child entry is checked against `isPathAllowed(_:home:)`
///   before measurement or removal.
/// - AI agent transcripts/logs (`~/.claude`, `~/.codex`, `~/.grok`, `orca`),
///   source repos, `~/Documents`, `~/Desktop`, `.env`, Keychains, and `.ssh`
///   are unconditionally rejected.
/// - Active compiler/build guards protect in-flight Rust and Xcode/Swift builds.
enum DiskCleanupEngine {
    enum Category: String, CaseIterable, Identifiable, Equatable, Sendable {
        case cargoCaches
        case nodeJsCaches
        case xcodeCaches
        case homebrewDevCaches
        case dockerPrune

        var id: String { rawValue }

        var title: String {
            switch self {
            case .cargoCaches:       return "Cargo Caches"
            case .nodeJsCaches:      return "Node / JS Package Caches"
            case .xcodeCaches:       return "Xcode DerivedData & Simulators"
            case .homebrewDevCaches: return "Homebrew & Dev Tool Caches"
            case .dockerPrune:       return "Docker Builder & Image Prune"
            }
        }

        var subtitle: String {
            switch self {
            case .cargoCaches:
                return "Registry tarballs, git db & idle incremental targets"
            case .nodeJsCaches:
                return "npm, pnpm, Yarn & Bun caches (never touches repo node_modules)"
            case .xcodeCaches:
                return "DerivedData & CoreSimulator caches"
            case .homebrewDevCaches:
                return "Opt-in: Homebrew, pip, uv, Puppeteer & Playwright caches"
            case .dockerPrune:
                return "Opt-in: docker builder prune -f & image prune -f"
            }
        }

        var isOptInByDefault: Bool {
            switch self {
            case .cargoCaches, .nodeJsCaches, .xcodeCaches:
                return false
            case .homebrewDevCaches, .dockerPrune:
                return true
            }
        }
    }

    struct ActiveBuildStatus: Equatable, Sendable {
        let rustProcesses: [String]
        let xcodeProcesses: [String]

        var rustActive: Bool { !rustProcesses.isEmpty }
        var xcodeActive: Bool { !xcodeProcesses.isEmpty }

        var anyActive: Bool { rustActive || xcodeActive }
    }

    struct TargetPath: Equatable, Sendable {
        let displayPath: String
        let resolvedPath: String
        let isIncrementalRust: Bool
    }

    struct ScanItem: Identifiable, Equatable, Sendable {
        let category: Category
        let paths: [String]
        let resolvedPaths: [String]
        let reclaimableBytes: UInt64
        let fileCount: Int
        var isEnabled: Bool
        let activeGuardWarning: String?
        let isAvailable: Bool
        let dockerAvailable: Bool
        let pnpmStoreExists: Bool

        var id: Category { category }
        var title: String { category.title }
        var subtitle: String { category.subtitle }
        var isOptInByDefault: Bool { category.isOptInByDefault }
    }

    struct ScanResult: Equatable, Sendable {
        let items: [ScanItem]
        let activeBuilds: ActiveBuildStatus
        let scannedAt: Date

        var totalSelectedBytes: UInt64 {
            items.filter(\.isEnabled).reduce(0) { $0 + $1.reclaimableBytes }
        }

        var totalSelectedFiles: Int {
            items.filter(\.isEnabled).reduce(0) { $0 + $1.fileCount }
        }

        var totalReclaimableBytes: UInt64 {
            items.reduce(0) { $0 + $1.reclaimableBytes }
        }
    }

    struct ExecutionResult: Equatable, Sendable {
        let beforeFreeBytes: UInt64
        let reclaimedBytes: UInt64
        let afterFreeBytes: UInt64
        let deletedFiles: Int
        let errors: [String]
    }

    // MARK: - Hard Safety Denylist

    private static let deniedComponents: Set<String> = [
        ".claude",
        ".codex",
        ".grok",
        "orca",
        ".ssh",
        ".aws",
        ".gnupg",
        ".kube",
        "keychains",
        ".env",
        ".git",
        "node_modules",
    ]

    private static let deniedTopLevelFolders: Set<String> = [
        "documents",
        "desktop",
        "downloads",
        "pictures",
        "music",
        "movies",
        "projects",
        "developer",
        "src",
        "code",
        "repos",
    ]

    private static let deniedSystemRoots: [String] = [
        "/",
        "/system",
        "/applications",
        "/library",
        "/bin",
        "/sbin",
        "/usr",
        "/etc",
        "/var",
        "/private",
    ]

    /// Strict path safety guard. Any path matching AI agent state, repositories,
    /// user documents/desktop, credentials, or system roots is unconditionally rejected.
    static func isPathAllowed(_ rawPath: String, home: String = NSHomeDirectory()) -> Bool {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let expandedHome = (home as NSString).standardizingPath
        let expandedPath = (trimmed as NSString).standardizingPath
        let resolvedHome = URL(fileURLWithPath: expandedHome).resolvingSymlinksInPath().path
        let resolvedPath = URL(fileURLWithPath: expandedPath).resolvingSymlinksInPath().path

        let lowerResolved = resolvedPath.lowercased()
        let lowerHome = resolvedHome.lowercased()

        // Never allow system roots or the home directory itself
        if deniedSystemRoots.contains(lowerResolved) || lowerResolved == lowerHome {
            return false
        }

        let homeComps = URL(fileURLWithPath: resolvedHome).pathComponents
        let pathComps = URL(fileURLWithPath: resolvedPath).pathComponents
        guard pathComps.count > homeComps.count,
              zip(homeComps, pathComps).allSatisfy({ $0.lowercased() == $1.lowercased() }) else {
            return false
        }

        let components = Array(pathComps.dropFirst(homeComps.count))
        guard !components.isEmpty else { return false }

        // Never delete ~/Library or critical Library subtrees as a whole
        if components.count == 1 && components[0].lowercased() == "library" { return false }
        if components.count >= 2 && components[0].lowercased() == "library" {
            let sub = components[1].lowercased()
            if sub == "mail" || sub == "containers" || sub == "group containers" {
                return false
            }
            if components.count == 2 && (sub == "caches" || sub == "application support" || sub == "developer") {
                return false
            }
        }

        // Reject any denied component anywhere in the relative path
        for comp in components {
            let lc = comp.lowercased()
            if deniedComponents.contains(lc) || lc.hasPrefix(".env.") {
                return false
            }
        }

        // Reject top-level user folders (Documents, Desktop, source repo roots, etc.)
        if deniedTopLevelFolders.contains(components[0].lowercased()) {
            return false
        }

        return true
    }

    // MARK: - Active Build Guard

    private static let rustBuildNames: Set<String> = ["cargo", "rustc", "rust-analyzer"]
    private static let xcodeBuildNames: Set<String> = ["xcodebuild", "swiftc", "swift-frontend"]

    static func detectActiveBuilds(runningProcessNames: [String]) -> ActiveBuildStatus {
        var rust: [String] = []
        var xcode: [String] = []
        var seenRust = Set<String>()
        var seenXcode = Set<String>()

        for raw in runningProcessNames {
            let name = (raw as NSString).lastPathComponent.lowercased()
            if rustBuildNames.contains(name) && seenRust.insert(name).inserted {
                rust.append(name)
            }
            if xcodeBuildNames.contains(name) && seenXcode.insert(name).inserted {
                xcode.append(name)
            }
        }
        return ActiveBuildStatus(rustProcesses: rust, xcodeProcesses: xcode)
    }

    static func currentActiveBuilds() -> ActiveBuildStatus {
        let names = Sampler().sample().map(\.name)
        return detectActiveBuilds(runningProcessNames: names)
    }

    // MARK: - Target Catalog

    static func targetPaths(
        for category: Category,
        home: String = NSHomeDirectory(),
        activeBuilds: ActiveBuildStatus
    ) -> [TargetPath] {
        let candidates: [(display: String, rel: String, isIncrementalRust: Bool)]
        switch category {
        case .cargoCaches:
            var list: [(String, String, Bool)] = [
                ("~/.cargo/registry/cache", ".cargo/registry/cache", false),
                ("~/.cargo/git/db", ".cargo/git/db", false),
            ]
            if !activeBuilds.rustActive {
                list.append(("~/.cargo/shared-target/debug/incremental", ".cargo/shared-target/debug/incremental", true))
            }
            candidates = list
        case .nodeJsCaches:
            candidates = [
                ("~/.npm/_cacache", ".npm/_cacache", false),
                ("~/.npm/_npx", ".npm/_npx", false),
                ("~/Library/Caches/pnpm", "Library/Caches/pnpm", false),
                ("~/Library/Caches/Yarn", "Library/Caches/Yarn", false),
                ("~/Library/Caches/bun", "Library/Caches/bun", false),
            ]
        case .xcodeCaches:
            candidates = [
                ("~/Library/Developer/Xcode/DerivedData", "Library/Developer/Xcode/DerivedData", false),
                ("~/Library/Developer/CoreSimulator/Caches", "Library/Developer/CoreSimulator/Caches", false),
            ]
        case .homebrewDevCaches:
            candidates = [
                ("~/Library/Caches/Homebrew", "Library/Caches/Homebrew", false),
                ("~/Library/Caches/pip", "Library/Caches/pip", false),
                ("~/.cache/uv", ".cache/uv", false),
                ("~/.cache/puppeteer", ".cache/puppeteer", false),
                ("~/Library/Caches/ms-playwright", "Library/Caches/ms-playwright", false),
            ]
        case .dockerPrune:
            candidates = []
        }

        let base = URL(fileURLWithPath: (home as NSString).standardizingPath)
        return candidates.compactMap { item in
            let full = base.appendingPathComponent(item.rel).path
            guard !isSymlink(full) else { return nil }
            let resolved = URL(fileURLWithPath: full).resolvingSymlinksInPath().path
            guard isPathAllowed(resolved, home: home) else { return nil }
            return TargetPath(displayPath: item.display, resolvedPath: resolved, isIncrementalRust: item.isIncrementalRust)
        }
    }

    // MARK: - Dry-Run Scan

    static func scan(home: String = NSHomeDirectory()) async -> ScanResult {
        await Task.detached(priority: .utility) {
            let activeBuilds = currentActiveBuilds()
            let dockerOk = isDockerDaemonResponsive()
            let pnpmBin = findExecutable(named: "pnpm")
            let pnpmStorePath = URL(fileURLWithPath: home).appendingPathComponent("Library/pnpm/store").path
            let pnpmStoreExists = pnpmBin != nil && FileManager.default.fileExists(atPath: pnpmStorePath)

            var items: [ScanItem] = []

            for category in Category.allCases {
                if category == .dockerPrune {
                    let warning = dockerOk ? nil : "Docker daemon is not running or docker CLI is unavailable."
                    items.append(ScanItem(
                        category: category,
                        paths: ["docker builder prune -f && docker image prune -f"],
                        resolvedPaths: [],
                        reclaimableBytes: 0,
                        fileCount: 0,
                        isEnabled: false,
                        activeGuardWarning: warning,
                        isAvailable: dockerOk,
                        dockerAvailable: dockerOk,
                        pnpmStoreExists: false
                    ))
                    continue
                }

                let targets = targetPaths(for: category, home: home, activeBuilds: activeBuilds)
                var totalBytes: UInt64 = 0
                var totalFiles = 0
                var existingDisplayPaths: [String] = []
                var existingResolvedPaths: [String] = []

                for t in targets {
                    guard FileManager.default.fileExists(atPath: t.resolvedPath) else { continue }
                    let stats = measureDirectory(atPath: t.resolvedPath, home: home)
                    if stats.bytes > 0 || stats.files > 0 {
                        totalBytes += stats.bytes
                        totalFiles += stats.files
                        existingDisplayPaths.append(t.displayPath)
                        existingResolvedPaths.append(t.resolvedPath)
                    }
                }

                var warning: String? = nil
                var defaultEnabled = !category.isOptInByDefault && totalBytes > 0

                if category == .cargoCaches && activeBuilds.rustActive {
                    let procs = activeBuilds.rustProcesses.joined(separator: ", ")
                    warning = "Active Rust build (\(procs)) — shared-target incremental protected; only idle registry/git caches shown."
                } else if category == .xcodeCaches && activeBuilds.xcodeActive {
                    let procs = activeBuilds.xcodeProcesses.joined(separator: ", ")
                    warning = "Active Xcode/Swift build (\(procs)) — DerivedData & Simulator caches protected."
                    defaultEnabled = false
                }

                if category == .nodeJsCaches && pnpmStoreExists {
                    existingDisplayPaths.append("pnpm store prune (orphans)")
                }

                items.append(ScanItem(
                    category: category,
                    paths: existingDisplayPaths.isEmpty ? targets.map(\.displayPath) : existingDisplayPaths,
                    resolvedPaths: existingResolvedPaths,
                    reclaimableBytes: totalBytes,
                    fileCount: totalFiles,
                    isEnabled: defaultEnabled,
                    activeGuardWarning: warning,
                    isAvailable: totalBytes > 0 || (category == .nodeJsCaches && pnpmStoreExists),
                    dockerAvailable: false,
                    pnpmStoreExists: category == .nodeJsCaches && pnpmStoreExists
                ))
            }

            return ScanResult(items: items, activeBuilds: activeBuilds, scannedAt: Date())
        }.value
    }

    // MARK: - Execute Cleanup

    static func execute(
        items: [ScanItem],
        home: String = NSHomeDirectory(),
        beforeFreeBytes: UInt64
    ) async -> ExecutionResult {
        await Task.detached(priority: .userInitiated) {
            let activeBuilds = currentActiveBuilds()
            var deletedFiles = 0
            var estimatedReclaimed: UInt64 = 0
            var errors: [String] = []

            for item in items where item.isEnabled {
                if item.category == .dockerPrune {
                    if let dockerBin = findExecutable(named: "docker"),
                       isDockerDaemonResponsive() {
                        let okBuilder = runCommand(dockerBin, args: ["builder", "prune", "-f"], timeout: 30)
                        let okImage = runCommand(dockerBin, args: ["image", "prune", "-f"], timeout: 30)
                        if !okBuilder || !okImage {
                            errors.append("Docker prune returned non-zero exit status.")
                        }
                    } else {
                        errors.append("Skipped Docker prune: daemon not responsive.")
                    }
                    continue
                }

                if item.category == .xcodeCaches && activeBuilds.xcodeActive {
                    errors.append("Skipped Xcode caches: active build detected (\(activeBuilds.xcodeProcesses.joined(separator: ", "))).")
                    continue
                }

                for path in item.resolvedPaths {
                    // Re-check incremental Rust guard at execution time
                    if item.category == .cargoCaches && activeBuilds.rustActive && path.contains("incremental") {
                        errors.append("Skipped Rust incremental cache: active build detected.")
                        continue
                    }
                    guard isPathAllowed(path, home: home) else {
                        errors.append("Blocked unsafe path: \(path)")
                        continue
                    }
                    let removed = removeContentsSafely(atPath: path, home: home)
                    deletedFiles += removed.files
                    estimatedReclaimed += removed.bytes
                    errors.append(contentsOf: removed.errors)
                }

                if item.category == .nodeJsCaches && item.pnpmStoreExists,
                   let pnpm = findExecutable(named: "pnpm") {
                    let pnpmStorePath = URL(fileURLWithPath: home).appendingPathComponent("Library/pnpm/store").path
                    if !isSymlink(pnpmStorePath) && isPathAllowed(pnpmStorePath, home: home) {
                        _ = runCommand(
                            pnpm,
                            args: ["--store-dir", pnpmStorePath, "store", "prune"],
                            timeout: 25,
                            currentDirectoryURL: URL(fileURLWithPath: NSTemporaryDirectory())
                        )
                    }
                }
            }

            let afterDisk = SystemStats.disk()
            let actualDelta = afterDisk.availableBytes > beforeFreeBytes
                ? (afterDisk.availableBytes - beforeFreeBytes)
                : estimatedReclaimed

            return ExecutionResult(
                beforeFreeBytes: beforeFreeBytes,
                reclaimedBytes: max(actualDelta, estimatedReclaimed),
                afterFreeBytes: afterDisk.availableBytes,
                deletedFiles: deletedFiles,
                errors: errors
            )
        }.value
    }

    // MARK: - Filesystem Helpers

    private static func isSymlink(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    static func measureDirectory(atPath path: String, home: String = NSHomeDirectory()) -> (bytes: UInt64, files: Int) {
        guard !isSymlink(path), isPathAllowed(path, home: home) else { return (0, 0) }
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: path)
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileSizeKey],
            options: [.skipsPackageDescendants]
        ) else {
            return (0, 0)
        }

        var bytes: UInt64 = 0
        var files = 0
        for case let url as URL in enumerator {
            guard isPathAllowed(url.path, home: home) else { continue }
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileSizeKey]) else {
                continue
            }
            if vals.isSymbolicLink == true { continue }
            if vals.isRegularFile == true {
                let sz = vals.totalFileAllocatedSize ?? vals.fileSize ?? 0
                bytes += UInt64(max(0, sz))
                files += 1
            }
        }
        return (bytes, files)
    }

    private static func removeContentsSafely(atPath dirPath: String, home: String) -> (bytes: UInt64, files: Int, errors: [String]) {
        guard !isSymlink(dirPath), isPathAllowed(dirPath, home: home) else {
            return (0, 0, ["Blocked unsafe path: \(dirPath)"])
        }
        // Verify O_NOFOLLOW | O_DIRECTORY at the kernel level before listing/deleting
        // so a symlink swap after scan cannot retarget the cleanup.
        let dirFD = Darwin.open(dirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dirFD >= 0 else {
            return (0, 0, ["Blocked symlink or non-directory: \(dirPath)"])
        }
        defer { Darwin.close(dirFD) }

        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: dirPath) else {
            return (0, 0, [])
        }

        var bytes: UInt64 = 0
        var files = 0
        var errors: [String] = []

        for entry in entries {
            let childPath = (dirPath as NSString).appendingPathComponent(entry)
            if isSymlink(childPath) {
                errors.append("Skipped symlink: \(entry)")
                continue
            }
            guard isPathAllowed(childPath, home: home) else {
                errors.append("Blocked unsafe entry: \(childPath)")
                continue
            }
            let stats = measureEntry(atPath: childPath, home: home)
            do {
                try fm.removeItem(atPath: childPath)
                bytes += stats.bytes
                files += max(1, stats.files)
            } catch {
                errors.append("Could not remove \(entry): \(error.localizedDescription)")
            }
        }
        return (bytes, files, errors)
    }

    private static func measureEntry(atPath path: String, home: String) -> (bytes: UInt64, files: Int) {
        guard !isSymlink(path) else { return (0, 0) }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return (0, 0) }
        if isDir.boolValue {
            return measureDirectory(atPath: path, home: home)
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
        return (size, 1)
    }

    // MARK: - Formatting & External Tools

    static func formatByteTally(_ bytes: UInt64) -> String {
        SystemStats.formatSize(bytes)
    }

    private static func findExecutable(named name: String) -> String? {
        let candidates = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "\(NSHomeDirectory())/.local/bin/\(name)",
            "\(NSHomeDirectory())/Library/pnpm/\(name)",
        ]
        if let hit = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return hit
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = "\(dir)/\(name)"
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    static func isDockerDaemonResponsive() -> Bool {
        guard let dockerBin = findExecutable(named: "docker") else { return false }
        return runCommand(dockerBin, args: ["info", "--format", "{{.ServerVersion}}"], timeout: 3)
    }

    private static func runCommand(
        _ executable: String,
        args: [String],
        timeout: TimeInterval,
        currentDirectoryURL: URL? = nil
    ) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        if let currentDirectoryURL {
            proc.currentDirectoryURL = currentDirectoryURL
        }
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        let done = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in done.signal() }
        do {
            try proc.run()
        } catch {
            return false
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            proc.terminate()
            if done.wait(timeout: .now() + 0.25) == .timedOut {
                _ = kill(proc.processIdentifier, SIGKILL)
                _ = done.wait(timeout: .now() + 0.25)
            }
            return false
        }
        return proc.terminationStatus == 0
    }
}
