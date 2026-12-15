import Darwin
import Foundation

/// Private-file helpers for ProcessX state.
///
/// `mkdir` and `Data.write` both honor the process umask, so a directory created
/// with `createDirectory` is typically `0755` and an atomic write is typically
/// `0644`. These helpers force the mode after creation and refuse to chmod or
/// append through a symlink.
enum SecureIO {
    /// Create `url` if needed and, when it is a real directory, set `mode`.
    /// A symlink at `url` is left untouched.
    @discardableResult
    static func ensureDirectory(_ url: URL, mode: mode_t = 0o700) -> Bool {
        let path = url.path
        var st = stat()
        if lstat(path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR else { return false }
            return chmod(path, mode) == 0
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            return false
        }
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return false }
        return chmod(path, mode) == 0
    }

    static func processXSupportDirectory() -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ProcessX", isDirectory: true)
        ensureDirectory(dir, mode: 0o700)
        return dir
    }

    /// Atomic replace. The final inode is chmod'd only when it is a regular file,
    /// so a symlink at `url` is not followed. Returns false when the data did not
    /// reach disk (or did not land as a regular file).
    @discardableResult
    static func writeAtomically(_ data: Data, to url: URL, mode: mode_t = 0o600) -> Bool {
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            return false
        }
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
        _ = chmod(url.path, mode)
        return true
    }

    /// Open `path` for append. `O_NOFOLLOW` rejects a symlink. `O_NONBLOCK`
    /// keeps a FIFO from blocking in `open` when nobody is reading (and from
    /// blocking when somebody is). After the open, the inode must be a regular
    /// file — a FIFO that passed `open` is closed and rejected. `O_NONBLOCK`
    /// is then cleared so a normal append does not return `EAGAIN`.
    /// Returns -1 on failure.
    static func openAppendNoFollow(_ path: String, mode: mode_t = 0o600) -> Int32 {
        var lst = stat()
        if lstat(path, &lst) == 0, (lst.st_mode & S_IFMT) == S_IFLNK {
            return -1
        }
        let fd = Darwin.open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode)
        guard fd >= 0 else { return -1 }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            return -1
        }
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        }
        _ = fchmod(fd, mode)
        return fd
    }

    static func mode(of path: String) -> mode_t? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return st.st_mode & 0o777
    }
}
