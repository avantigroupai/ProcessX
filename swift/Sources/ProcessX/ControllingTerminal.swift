import Darwin
import Foundation

/// Whether a process has a controlling terminal, read from the kernel.
///
/// This is `proc_bsdinfo` (`PROC_PIDTBSDINFO`): `PROC_FLAG_CTTY`,
/// `PROC_FLAG_CONTROLT`, and `e_tdev`. It is not `isatty` on stdio, not the
/// foreground process group, not the executable name, and not the parent chain.
/// A background job in a terminal still has the session's controlling tty.
/// Redirecting its stdout does not clear that. `setsid` does.
///
/// A failed read is unknown. Unknown blocks a hard stop. A pid whose start
/// time or path no longer matches is a different process and is not signalled
/// at all — not stopped, and not continued.
enum ControllingTerminal {
    /// `PROC_FLAG_CTTY` from `<sys/proc_info.h>`.
    static let cttyFlag: UInt32 = 0x40
    /// `PROC_FLAG_CONTROLT` from `<sys/proc_info.h>`.
    static let controltFlag: UInt32 = 0x80
    /// Darwin `NODEV` (`(dev_t)-1`) stored in `proc_bsdinfo.e_tdev`.
    static let noDevice: UInt32 = 0xffff_ffff

    enum State: Equatable {
        case present
        case absent
        /// `proc_pidinfo` failed or was short. Not proof of either state.
        case unknown
    }

    /// What a hard stop may do with this pid right now.
    enum Decision: Equatable {
        /// Same process, no controlling terminal.
        case allow
        /// Same process, it has a controlling terminal. Do not SIGSTOP.
        /// A hold this tool already owns may be released with SIGCONT.
        case refuseTerminal
        /// The kernel would not say. Do not signal.
        case refuseUnknown
        /// The pid is dead or belongs to a different process. Do not signal.
        case refuseIdentity
    }

    static func state(of info: proc_bsdinfo) -> State {
        if info.pbi_flags & (cttyFlag | controltFlag) != 0 { return .present }
        // A device number other than NODEV means the session has a tty even
        // when a flag bit this build does not recognise was the only hint.
        if info.e_tdev != noDevice { return .present }
        return .absent
    }

    static func state(of pid: pid_t) -> State {
        guard pid > 0, let info = processBSDInfo(of: pid) else { return .unknown }
        if info.pbi_pid != UInt32(truncatingIfNeeded: pid) { return .unknown }
        return state(of: info)
    }

    /// Identity-bound decision. `startedAtSec == 0` skips the start-time
    /// compare (a caller that has not sampled one yet) but still requires a
    /// successful read and a matching path when `path` is non-empty.
    static func decision(pid: pid_t, path: String, startedAtSec: UInt64, startedAtUsec: UInt64) -> Decision {
        guard pid > 0, let info = processBSDInfo(of: pid) else { return .refuseUnknown }
        if info.pbi_pid != UInt32(truncatingIfNeeded: pid) { return .refuseIdentity }
        if info.pbi_status == 5 { return .refuseIdentity } // SZOMB
        if startedAtSec > 0 {
            if UInt64(info.pbi_start_tvsec) != startedAtSec
                || UInt64(info.pbi_start_tvusec) != startedAtUsec {
                return .refuseIdentity
            }
        }
        if !path.isEmpty, executablePath(of: pid) != path { return .refuseIdentity }
        switch state(of: info) {
        case .absent: return .allow
        case .present: return .refuseTerminal
        case .unknown: return .refuseUnknown
        }
    }

    static func blocksHardStop(_ decision: Decision) -> Bool {
        if case .allow = decision { return false }
        return true
    }

    /// User-facing reason. `offerSlowDown` is false for the shell or terminal
    /// itself, where lowering priority would lag typing.
    static func explanation(state: State, offerSlowDown: Bool) -> String? {
        let base: String
        switch state {
        case .absent:
            return nil
        case .present:
            base = "it has a controlling terminal — suspending it can interrupt the shell and terminal input"
        case .unknown:
            base = "its controlling terminal could not be confirmed, so a hard cap stays off"
        }
        if offerSlowDown { return base + ". Use Slow Down instead" }
        return base
    }

    static func isTerminalRefusal(_ reason: String?) -> Bool {
        guard let reason else { return false }
        return reason.contains("controlling terminal")
    }
}
