import Darwin
import Foundation

/// A child the self-test is allowed to signal.
///
/// `POSIX_SPAWN_SETSID` (`0x0400` in `<sys/spawn.h>`) makes the child a session
/// leader with no controlling terminal. A `Foundation.Process` child inherits
/// this process's session, so a suite launched from Terminal.app would SIGSTOP
/// a real interactive job. Every victim the suite stops or hard-caps is spawned
/// here instead. The production signal path does not use this type.
protocol SpawnedChild: AnyObject {
    var processIdentifier: pid_t { get }
    var isRunning: Bool { get }
    func terminate()
    func waitUntilExit()
}

extension Process: SpawnedChild {}

final class DetachedProcess: SpawnedChild {
    var executableURL: URL?
    var arguments: [String] = []
    var standardOutput: Any?
    var standardError: Any?
    private(set) var processIdentifier: pid_t = 0
    private var reaped = false

    var isRunning: Bool {
        guard processIdentifier > 0, !reaped else { return false }
        var status: Int32 = 0
        let result = waitpid(processIdentifier, &status, WNOHANG)
        if result == 0 { return true }
        reaped = true
        return false
    }

    func run() throws {
        guard processIdentifier == 0 else { throw POSIXError(.EALREADY) }
        guard let executableURL else { throw POSIXError(.ENOENT) }
        let path = executableURL.path
        guard access(path, X_OK) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { throw POSIXError(.ENOMEM) }
        defer { posix_spawnattr_destroy(&attr) }
        // POSIX_SPAWN_SETSID (0x0400) drops the controlling terminal.
        // POSIX_SPAWN_CLOEXEC_DEFAULT (0x4000) closes every other inherited
        // descriptor, so a background child cannot hold the parent's pipe open.
        // Swift does not import either macro.
        guard posix_spawnattr_setflags(&attr, Int16(0x0400 | 0x4000)) == 0 else { throw POSIXError(.EINVAL) }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw POSIXError(.ENOMEM) }
        defer { posix_spawn_file_actions_destroy(&actions) }

        var closeAfter: [FileHandle] = []
        try redirect(&actions, standardOutput, to: STDOUT_FILENO, closeAfter: &closeAfter)
        try redirect(&actions, standardError, to: STDERR_FILENO, closeAfter: &closeAfter)
        if standardOutput == nil {
            guard posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0 else {
                throw POSIXError(.EIO)
            }
        }
        if standardError == nil {
            guard posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0 else {
                throw POSIXError(.EIO)
            }
        }
        guard posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0 else {
            throw POSIXError(.EIO)
        }

        var owned: [UnsafeMutablePointer<CChar>] = [strdup(path)]
        for arg in arguments { owned.append(strdup(arg)) }
        defer { for pointer in owned { free(pointer) } }
        var argv: [UnsafeMutablePointer<CChar>?] = owned.map { $0 }
        argv.append(nil)

        var pid: pid_t = 0
        let rc: Int32 = argv.withUnsafeMutableBufferPointer { buffer in
            posix_spawn(&pid, path, &actions, &attr, buffer.baseAddress, environ)
        }
        guard rc == 0 else { throw POSIXError(POSIXErrorCode(rawValue: rc) ?? .EIO) }
        processIdentifier = pid
        for handle in closeAfter { try? handle.close() }
    }

    /// Continue first. A stopped child never delivers SIGTERM, and a test that
    /// failed mid-cap must not leave its own child suspended.
    func terminate() {
        guard processIdentifier > 0 else { return }
        _ = kill(processIdentifier, SIGCONT)
        _ = kill(processIdentifier, SIGTERM)
    }

    func waitUntilExit() {
        guard processIdentifier > 0, !reaped else { return }
        var status: Int32 = 0
        while true {
            let result = waitpid(processIdentifier, &status, 0)
            if result == processIdentifier || (result < 0 && errno != EINTR) {
                reaped = true
                return
            }
        }
    }

    private func redirect(_ actions: UnsafeMutablePointer<posix_spawn_file_actions_t?>,
                          _ output: Any?, to fd: Int32, closeAfter: inout [FileHandle]) throws {
        if let pipe = output as? Pipe {
            let source = pipe.fileHandleForWriting.fileDescriptor
            guard posix_spawn_file_actions_adddup2(actions, source, fd) == 0 else { throw POSIXError(.EIO) }
            let readEnd = pipe.fileHandleForReading.fileDescriptor
            if readEnd != fd {
                _ = posix_spawn_file_actions_addclose(actions, readEnd)
            }
            if source != fd {
                _ = posix_spawn_file_actions_addclose(actions, source)
            }
            closeAfter.append(pipe.fileHandleForWriting)
            return
        }
        if output is FileHandle {
            guard posix_spawn_file_actions_addopen(actions, fd, "/dev/null", O_WRONLY, 0) == 0 else {
                throw POSIXError(.EIO)
            }
        }
    }
}
