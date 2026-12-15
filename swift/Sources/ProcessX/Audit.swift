import Darwin
import Foundation

/// Append-only log of every priority change, with the call site that caused it.
///
/// This exists because a batch of throttles once appeared that could not be
/// attributed after the fact. A tool that can reprioritise 90 of your processes
/// must be able to answer "what did this, and when" — the store alone only says
/// *that* it happened.
///
/// ~/Library/Logs/ProcessX/audit.log — rotated when it exceeds ~5 MB.
enum Audit {
    private static let maxBytes: UInt64 = 5 * 1024 * 1024

    nonisolated(unsafe) static var logURL: URL = {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/ProcessX", isDirectory: true)
        SecureIO.ensureDirectory(dir, mode: 0o700)
        return dir.appendingPathComponent("audit.log")
    }()

    private static let fmt: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let queue = DispatchQueue(label: "processx.audit")

    static func log(_ message: String) {
        // Two frames up is the caller of ThrottleStore.add/remove — the actual
        // decision site (button handler, QuickFast, auto-tame tick).
        let caller = Thread.callStackSymbols.dropFirst(2).prefix(3)
            .map { symbol -> String in
                let parts = symbol.split(separator: " ", omittingEmptySubsequences: true)
                return parts.count > 3 ? String(parts[3]) : symbol
            }
            .joined(separator: " <- ")

        let line = "\(fmt.string(from: Date())) pid=\(getpid()) \(message) via \(caller)\n"
        queue.async {
            rotateIfNeeded()
            _ = appendNoFollow(line)
        }
    }

    /// Block until queued audit writes have finished. Used by `--selftest`.
    static func flush() {
        queue.sync {}
    }

    /// `processx.audit` is long-lived. Give its worker the emergency alt stack
    /// even if the thread was pooled before `CapEmergency.install()`.
    static func armEmergencyAltStack() {
        queue.sync { _ = CapEmergency.armCallingThread() }
    }

    /// Self-test: the audit queue's thread has an alt stack after arming.
    static func workerHasAltStack() -> Bool {
        queue.sync { CapEmergency.callingThreadHasAltStack() }
    }

    /// Append with `O_NOFOLLOW | O_APPEND`. A symlink at the log path is rejected.
    @discardableResult
    static func appendNoFollow(_ line: String) -> Bool {
        let path = logURL.path
        let parent = logURL.deletingLastPathComponent()
        if parent.lastPathComponent == "ProcessX" {
            SecureIO.ensureDirectory(parent, mode: 0o700)
        }
        let fd = SecureIO.openAppendNoFollow(path, mode: 0o600)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        let bytes = Array(line.utf8)
        var off = 0
        while off < bytes.count {
            let n = bytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.write(fd, base.advanced(by: off), bytes.count - off)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            off += n
        }
        return true
    }

    /// Keep the log bounded: archive to audit.log.1 and start fresh.
    private static func rotateIfNeeded() {
        let path = logURL.path
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= off_t(maxBytes) else { return }
        let backup = logURL.deletingLastPathComponent().appendingPathComponent("audit.log.1")
        var bst = stat()
        if lstat(backup.path, &bst) == 0, (bst.st_mode & S_IFMT) != S_IFLNK {
            backup.path.withCString { _ = unlink($0) }
        }
        _ = path.withCString { src in
            backup.path.withCString { dst in
                rename(src, dst)
            }
        }
    }

    static var path: String { logURL.path }
}
