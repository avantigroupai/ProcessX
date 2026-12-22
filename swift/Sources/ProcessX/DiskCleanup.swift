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

    /// What a cleanup run did, with measured and estimated bytes kept apart.
    ///
    /// `measuredFreeDeltaBytes` is the volume's free space after minus before:
    /// the only number that says what was actually reclaimed. It can be smaller
    /// than what was unlinked (hard links such as pnpm's store, APFS clones, and
    /// blocks pinned by local Time Machine snapshots free nothing) and it is
    /// moved by anything else writing to the disk meanwhile.
    /// `estimatedUnlinkedBytes` is the logical size of the files unlinked — an
    /// upper-bound estimate, labelled as such wherever it is shown.
    struct ExecutionResult: Equatable, Sendable {
        let beforeFreeBytes: UInt64
        let afterFreeBytes: UInt64
        let measuredFreeDeltaBytes: Int64
        let estimatedUnlinkedBytes: UInt64
        let deletedFiles: Int
        let errors: [String]

        /// Measured reclaimed space, floored at zero.
        var measuredReclaimedBytes: UInt64 {
            measuredFreeDeltaBytes > 0 ? UInt64(measuredFreeDeltaBytes) : 0
        }
    }

    /// Build the result from the two free-space readings and the unlink tally.
    /// Never folds the estimate into the measured figure.
    static func summarize(beforeFreeBytes: UInt64, afterFreeBytes: UInt64,
                          estimatedUnlinkedBytes: UInt64, deletedFiles: Int,
                          errors: [String]) -> ExecutionResult {
        let delta = Int64(clamping: Int128(afterFreeBytes) - Int128(beforeFreeBytes))
        return ExecutionResult(beforeFreeBytes: beforeFreeBytes, afterFreeBytes: afterFreeBytes,
                               measuredFreeDeltaBytes: delta,
                               estimatedUnlinkedBytes: estimatedUnlinkedBytes,
                               deletedFiles: deletedFiles, errors: errors)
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

    /// Home dot-directories that are real cache trees. Every other home dotfile
    /// (`~/.zshrc`, `~/.gitconfig`, `~/.npmrc`, `~/.cursor`, `~/.orca`, …) is denied.
    private static let cacheDotDirectories: Set<String> = [".cargo", ".npm", ".cache"]

    /// Whole trees under Application Support, matched as a path prefix.
    private static let protectedAppSupportNames: Set<String> = ["claude", "cursor", "codex"]

    /// Fixed trusted prefixes for helper binaries. Never `PATH` or `~/.local/bin`.
    static let trustedBinaryRoots: [String] = ["/opt/homebrew/bin", "/usr/local/bin"]

    /// Runs after the cleanup root fd is pinned and before any unlink.
    /// Production leaves this nil. The self-test uses it to swap the path for a symlink.
    nonisolated(unsafe) static var removeContentsTestHook: (() -> Void)?

    /// Strict path safety guard. Any path matching AI agent state, repositories,
    /// user documents/desktop, credentials, or system roots is unconditionally rejected.
    ///
    /// `followSymlinks` is false for the fd walk: the names were reached with
    /// `O_NOFOLLOW`, so the denylist must see those names rather than a path
    /// that was swapped for a symlink after the directory fd was opened.
    static func isPathAllowed(_ rawPath: String, home: String = NSHomeDirectory(), followSymlinks: Bool = true) -> Bool {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let resolvedHome = followSymlinks
            ? URL(fileURLWithPath: (home as NSString).standardizingPath).resolvingSymlinksInPath().path
            : lexicalPath(home)
        let resolvedPath = followSymlinks
            ? URL(fileURLWithPath: (trimmed as NSString).standardizingPath).resolvingSymlinksInPath().path
            : lexicalPath(trimmed)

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

        // Never delete ~/Library or critical Library subtrees as a whole.
        // CloudStorage, Mobile Documents, Messages, Safari, and Accounts are
        // the user's synced files and credentials — the whole subtree, not
        // just the directory itself. Caches / Application Support / Developer
        // stay denied only as the directory (their children are the cleanup
        // catalog) .
        if components.count == 1 && components[0].lowercased() == "library" { return false }
        if components.count >= 2 && components[0].lowercased() == "library" {
            let sub = components[1].lowercased()
            if ["mail", "containers", "group containers",
                "cloudstorage", "mobile documents", "messages", "safari", "accounts"].contains(sub) {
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

        // Non-cache home dotfiles, including `~/.cursor` and `~/.orca`.
        if components[0].hasPrefix(".") {
            let top = components[0].lowercased()
            if !cacheDotDirectories.contains(top) {
                return false
            }
        }

        // `~/Library/Application Support/{Claude,Cursor,Codex}` and everything under them.
        if components.count >= 3,
           components[0].lowercased() == "library",
           components[1].lowercased() == "application support",
           protectedAppSupportNames.contains(components[2].lowercased()) {
            return false
        }

        return true
    }

    /// Collapse `.` and `..` without looking at the filesystem, so a symlink
    /// swapped onto a path component cannot change the denylist decision.
    private static func lexicalPath(_ raw: String) -> String {
        let expanded = (raw as NSString).expandingTildeInPath
        var out: [String] = []
        for part in (expanded as NSString).pathComponents {
            if part == "." || part.isEmpty { continue }
            if part == ".." {
                if let last = out.last, last != "/" { out.removeLast() }
                continue
            }
            out.append(part)
        }
        if out.isEmpty { return "/" }
        if out.count == 1 && out[0] == "/" { return "/" }
        if out.first == "/" {
            return "/" + out.dropFirst().joined(separator: "/")
        }
        return NSString.path(withComponents: out)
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

    /// Exact canonical relative paths under `home` that Emergency Cleanup's built-in catalog scans.
    private static let allowedCleanupRelatives: Set<String> = [
        ".cargo/registry/cache",
        ".cargo/git/db",
        ".cargo/shared-target/debug/incremental",
        ".npm/_cacache",
        ".npm/_npx",
        "Library/Caches/pnpm",
        "Library/Caches/Yarn",
        "Library/Caches/bun",
        "Library/Developer/Xcode/DerivedData",
        "Library/Developer/CoreSimulator/Caches",
        "Library/Caches/Homebrew",
        "Library/Caches/pip",
        ".cache/uv",
        ".cache/puppeteer",
        "Library/Caches/ms-playwright",
    ]

    /// Resolve `dirPath` to `(baseHome, relative)` under `home` without traversing
    /// symlinks inside `home`. Handles macOS system prefix links on `home` itself
    /// (e.g. `/var/folders/...` vs `/private/var/folders/...`).
    private static func relativeUnderHome(dirPath: String, home: String) -> (baseHome: String, relative: String)? {
        let lexHome = lexicalPath(home)
        let lexFull = lexicalPath(dirPath)
        let lexPrefix = lexHome == "/" ? "/" : lexHome + "/"
        let baseHome: String
        let relative: String
        if lexFull.hasPrefix(lexPrefix) {
            baseHome = lexHome
            relative = String(lexFull.dropFirst(lexPrefix.count))
        } else {
            let canonHome = URL(fileURLWithPath: lexHome).resolvingSymlinksInPath().path
            let canonPrefix = canonHome == "/" ? "/" : canonHome + "/"
            guard lexFull.hasPrefix(canonPrefix) else { return nil }
            baseHome = canonHome
            relative = String(lexFull.dropFirst(canonPrefix.count))
        }
        let parts = relative.split(separator: "/").map(String.init)
        guard !parts.isEmpty,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return (baseHome, parts.joined(separator: "/"))
    }

    /// True when `relative` under `home` is an allowed cache cleanup root: either one
    /// of the 15 canonical built-in cleanup targets (or a subpath inside one), or a
    /// specific child cache directory under `Library/Caches/<entry>` or `.cache/<entry>`
    /// (as piped from `diskx scan --json` / `asys dev-scan --json`). Never allows
    /// `Library/Caches` or `.cache` as a whole, and never allows non-cache trees such as
    /// `workspace/uv`, `Library/Application Support/...`, or `Library/Preferences/...`.
    private static func isAllowedCleanupRelative(_ relative: String) -> Bool {
        let parts = relative.split(separator: "/").map(String.init)
        guard !parts.isEmpty,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return false }
        let lowerParts = parts.map { $0.lowercased() }
        let lowerJoined = lowerParts.joined(separator: "/")
        for allowed in allowedCleanupRelatives {
            let la = allowed.lowercased()
            if lowerJoined == la || lowerJoined.hasPrefix(la + "/") {
                return true
            }
        }
        if lowerParts.count >= 3 && lowerParts[0] == "library" && lowerParts[1] == "caches" {
            return true
        }
        if lowerParts.count >= 2 && lowerParts[0] == ".cache" {
            return true
        }
        return false
    }

    /// Validate an external cleanup candidate (e.g. `cleanup --from-stdin`). Returns
    /// `nil` when safe to measure/clean, or a human-readable rejection reason when
    /// any leaf/intermediate symlink, hard denylist rule, or non-cache root is hit.
    static func cleanupRejectionReason(for rawPath: String, home: String = NSHomeDirectory()) -> String? {
        if isSymlink(rawPath) {
            return "symlink rejected"
        }
        if let (baseHome, relative) = relativeUnderHome(dirPath: rawPath, home: home) {
            if hasSymlinkUnderHome(homePath: baseHome, relative: relative) {
                return "symlink rejected"
            }
            guard isPathAllowed(rawPath, home: baseHome, followSymlinks: false),
                  isPathAllowed(rawPath, home: home, followSymlinks: true) else {
                return "blocked by DiskCleanup safety denylist"
            }
            guard isAllowedCleanupRelative(relative) else {
                return "blocked: outside allowed cache roots"
            }
            return nil
        }
        if !isPathAllowed(rawPath, home: home, followSymlinks: false)
            || !isPathAllowed(rawPath, home: home, followSymlinks: true) {
            return "blocked by DiskCleanup safety denylist"
        }
        return "blocked: outside allowed cache roots"
    }

    /// True when any existing component of `relative` under `homePath` is a symlink
    /// (or cannot be inspected cleanly). Non-existent trailing components return false
    /// so dry-run target catalogs still list uncreated cache paths without following links.
    private static func hasSymlinkUnderHome(homePath: String, relative: String) -> Bool {
        var cur = homePath
        for part in relative.split(separator: "/") {
            cur = (cur as NSString).appendingPathComponent(String(part))
            var st = stat()
            if lstat(cur, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFLNK { return true }
            } else if errno == ENOENT {
                break
            } else {
                return true
            }
        }
        return false
    }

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

        let basePath = lexicalPath(home)
        return candidates.compactMap { item in
            guard allowedCleanupRelatives.contains(item.rel) else { return nil }
            guard !hasSymlinkUnderHome(homePath: basePath, relative: item.rel) else { return nil }
            let full = (basePath as NSString).appendingPathComponent(item.rel)
            guard isPathAllowed(full, home: basePath, followSymlinks: false) else { return nil }
            return TargetPath(displayPath: item.display, resolvedPath: full, isIncrementalRust: item.isIncrementalRust)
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
                    let baseHome = lexicalPath(home)
                    let pnpmStorePath = (baseHome as NSString).appendingPathComponent("Library/pnpm/store")
                    if !hasSymlinkUnderHome(homePath: baseHome, relative: "Library/pnpm/store")
                        && isPathAllowed(pnpmStorePath, home: baseHome, followSymlinks: false),
                       let work = makePrivateWorkDirectory() {
                        defer { try? FileManager.default.removeItem(at: work) }
                        _ = runCommand(
                            pnpm,
                            args: ["--store-dir", pnpmStorePath, "store", "prune"],
                            timeout: 25,
                            currentDirectoryURL: work
                        )
                    }
                }
            }

            let afterDisk = SystemStats.disk()
            return summarize(beforeFreeBytes: beforeFreeBytes,
                             afterFreeBytes: afterDisk.availableBytes,
                             estimatedUnlinkedBytes: estimatedReclaimed,
                             deletedFiles: deletedFiles,
                             errors: errors)
        }.value
    }

    // MARK: - Filesystem Helpers

    static func isSymlink(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    static func measureDirectory(atPath path: String, home: String = NSHomeDirectory()) -> (bytes: UInt64, files: Int) {
        guard !isSymlink(path), isPathAllowed(path, home: home, followSymlinks: false) else { return (0, 0) }
        let dirFD = openCleanupRoot(dirPath: path, home: home)
        guard dirFD >= 0 else { return (0, 0) }
        defer { Darwin.close(dirFD) }

        var rootStat = stat()
        guard fstat(dirFD, &rootStat) == 0, (rootStat.st_mode & S_IFMT) == S_IFDIR else { return (0, 0) }
        return measureTree(dirFD: dirFD, logicalPath: path, home: home, rootDev: rootStat.st_dev, depth: 0)
    }

    private static func measureTree(
        dirFD: Int32,
        logicalPath: String,
        home: String,
        rootDev: dev_t,
        depth: Int
    ) -> (bytes: UInt64, files: Int) {
        guard depth <= 128 else { return (0, 0) }
        let listFD = Darwin.dup(dirFD)
        guard listFD >= 0 else { return (0, 0) }
        guard let dirp = fdopendir(listFD) else {
            Darwin.close(listFD)
            return (0, 0)
        }
        defer { closedir(dirp) }

        var bytes: UInt64 = 0
        var files = 0
        while let ent = readdir(dirp) {
            guard let name = direntName(ent), name != ".", name != ".." else { continue }
            let childLogical = (logicalPath as NSString).appendingPathComponent(name)
            var st = stat()
            guard name.withCString({ fstatat(dirFD, $0, &st, AT_SYMLINK_NOFOLLOW) }) == 0 else { continue }
            let kind = st.st_mode & S_IFMT
            if kind == S_IFLNK || st.st_dev != rootDev { continue }
            guard isPathAllowed(childLogical, home: home, followSymlinks: false) else { continue }
            if kind == S_IFDIR {
                let childFD = name.withCString {
                    openat(dirFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard childFD >= 0 else { continue }
                let sub = measureTree(dirFD: childFD, logicalPath: childLogical, home: home,
                                      rootDev: rootDev, depth: depth + 1)
                Darwin.close(childFD)
                bytes += sub.bytes
                files += sub.files
            } else if kind == S_IFREG {
                let alloc = st.st_blocks > 0 ? UInt64(st.st_blocks) * 512 : UInt64(max(0, st.st_size))
                bytes += alloc
                files += 1
            }
        }
        return (bytes, files)
    }

    /// `O_NOFOLLOW_ANY` from `<fcntl.h>` (macOS 11+). `O_NOFOLLOW` refuses only
    /// the last component, so `~/Library/Caches` → somewhere else still opens
    /// and the walk deletes the target. Any intermediate symlink fails closed.
    ///
    /// Applied to the path *relative to home*, not to the absolute path. `/var`
    /// and `/tmp` are symlinks to `/private/…`; flagging those would refuse
    /// every temp-home test and any home reached through a system prefix link.
    /// The home directory itself is opened normally, then `openat` walks only
    /// `Library/Caches/…` with `O_NOFOLLOW_ANY`.
    private static let oNoFollowAny: Int32 = 0x20000000

    /// Directory fd for an allowlisted cleanup root. -1 when any component under
    /// `home` is a symlink, `dirPath` is not lexically inside `home`, or the
    /// relative path is not an allowed cache cleanup root.
    private static func openCleanupRoot(dirPath: String, home: String) -> Int32 {
        guard let (baseHome, relative) = relativeUnderHome(dirPath: dirPath, home: home),
              isAllowedCleanupRelative(relative),
              !hasSymlinkUnderHome(homePath: baseHome, relative: relative) else { return -1 }
        let homeFD = Darwin.open(baseHome, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard homeFD >= 0 else { return -1 }
        defer { Darwin.close(homeFD) }
        // `O_NOFOLLOW | O_NOFOLLOW_ANY` is EINVAL. `O_NOFOLLOW_ANY` already
        // refuses every component, including the last.
        return relative.withCString {
            openat(homeFD, $0, O_RDONLY | O_DIRECTORY | oNoFollowAny | O_CLOEXEC)
        }
    }

    /// Delete the children of `dirPath` using only the directory fd from
    /// `openat(home, relative, O_DIRECTORY | O_NOFOLLOW_ANY)`.
    /// Listing goes through `fdopendir` on a dup of that fd. Descendants are
    /// opened with `openat(..., O_NOFOLLOW)` and removed with `unlinkat`. A
    /// symlink swapped onto `dirPath` after the open cannot retarget the walk,
    /// symlinks are not followed, and a child whose `st_dev` differs from the
    /// cache root is left in place.
    static func removeContentsSafely(atPath dirPath: String, home: String) -> (bytes: UInt64, files: Int, errors: [String]) {
        guard !isSymlink(dirPath), isPathAllowed(dirPath, home: home, followSymlinks: false) else {
            return (0, 0, ["Blocked unsafe path: \(dirPath)"])
        }
        let dirFD = openCleanupRoot(dirPath: dirPath, home: home)
        guard dirFD >= 0 else {
            return (0, 0, ["Blocked symlink, non-cache root, or non-directory: \(dirPath)"])
        }
        defer { Darwin.close(dirFD) }

        var rootStat = stat()
        guard fstat(dirFD, &rootStat) == 0, (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            return (0, 0, ["Blocked symlink or non-directory: \(dirPath)"])
        }

        removeContentsTestHook?()
        return unlinkTree(
            dirFD: dirFD,
            logicalPath: dirPath,
            home: home,
            rootDev: rootStat.st_dev,
            depth: 0
        )
    }

    private static func unlinkTree(
        dirFD: Int32,
        logicalPath: String,
        home: String,
        rootDev: dev_t,
        depth: Int
    ) -> (bytes: UInt64, files: Int, errors: [String]) {
        if depth > 128 {
            return (0, 0, ["Skipped too-deep directory: \(logicalPath)"])
        }
        let listFD = Darwin.dup(dirFD)
        guard listFD >= 0 else {
            return (0, 0, ["Could not list directory: \(logicalPath)"])
        }
        guard let dirp = fdopendir(listFD) else {
            Darwin.close(listFD)
            return (0, 0, ["Could not list directory: \(logicalPath)"])
        }
        defer { closedir(dirp) }

        var bytes: UInt64 = 0
        var files = 0
        var errors: [String] = []

        while let ent = readdir(dirp) {
            guard let name = direntName(ent), name != ".", name != ".." else { continue }
            let childLogical = (logicalPath as NSString).appendingPathComponent(name)
            var st = stat()
            let stRc = name.withCString { fstatat(dirFD, $0, &st, AT_SYMLINK_NOFOLLOW) }
            guard stRc == 0 else {
                errors.append("Could not stat \(name)")
                continue
            }
            let kind = st.st_mode & S_IFMT
            if kind == S_IFLNK {
                errors.append("Skipped symlink: \(name)")
                continue
            }
            if st.st_dev != rootDev {
                errors.append("Skipped mountpoint: \(name)")
                continue
            }
            guard isPathAllowed(childLogical, home: home, followSymlinks: false) else {
                errors.append("Blocked unsafe entry: \(childLogical)")
                continue
            }
            if kind == S_IFDIR {
                let childFD = name.withCString {
                    openat(dirFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard childFD >= 0 else {
                    errors.append("Could not open \(name)")
                    continue
                }
                let sub = unlinkTree(
                    dirFD: childFD,
                    logicalPath: childLogical,
                    home: home,
                    rootDev: rootDev,
                    depth: depth + 1
                )
                Darwin.close(childFD)
                bytes += sub.bytes
                files += sub.files
                errors.append(contentsOf: sub.errors)
                if name.withCString({ unlinkat(dirFD, $0, AT_REMOVEDIR) }) != 0, errno != ENOTEMPTY {
                    errors.append("Could not remove directory \(name): \(String(cString: strerror(errno)))")
                }
            } else {
                let size = st.st_size > 0 ? UInt64(st.st_size) : 0
                if name.withCString({ unlinkat(dirFD, $0, 0) }) == 0 {
                    bytes += size
                    files += 1
                } else {
                    errors.append("Could not remove \(name): \(String(cString: strerror(errno)))")
                }
            }
        }
        return (bytes, files, errors)
    }

    private static func direntName(_ entry: UnsafeMutablePointer<dirent>) -> String? {
        let namlen = Int(entry.pointee.d_namlen)
        guard namlen > 0 else { return nil }
        return withUnsafePointer(to: &entry.pointee.d_name) { namePtr in
            namePtr.withMemoryRebound(to: UInt8.self, capacity: namlen) { bytes in
                let buf = UnsafeBufferPointer(start: bytes, count: namlen)
                return String(bytes: buf, encoding: .utf8)
            }
        }
    }

    // MARK: - Formatting & External Tools

    static func formatByteTally(_ bytes: UInt64) -> String {
        SystemStats.formatSize(bytes)
    }

    /// Resolve `docker` / `pnpm` under fixed trusted prefixes only.
    static func trustedExecutable(named name: String, isExecutable: (String) -> Bool) -> String? {
        guard !name.isEmpty, !name.contains("/"), !name.hasPrefix("-"), !name.contains("..") else { return nil }
        for root in trustedBinaryRoots {
            let path = (root as NSString).appendingPathComponent(name)
            if isExecutable(path) { return path }
        }
        return nil
    }

    private static func findExecutable(named name: String) -> String? {
        trustedExecutable(named: name) { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Empty private directory from `mkdtemp`, not `TMPDIR` / `NSTemporaryDirectory()`.
    static func makePrivateWorkDirectory() -> URL? {
        let template = "/tmp/processx-pnpm-XXXXXX"
        var bytes = Array(template.utf8CString)
        let created: String? = bytes.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress, mkdtemp(base) != nil else { return nil }
            return String(cString: base)
        }
        guard let created else { return nil }
        _ = chmod(created, 0o700)
        return URL(fileURLWithPath: created, isDirectory: true)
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
