import Foundation

/// Which processes may be touched, and which QuickFast/auto-tame should target.
/// This is the ported policy layer — the decisions, not the plumbing.
enum Policy {

    /// Never throttled, even on explicit request: slowing the window server or
    /// the login session is the opposite of what this tool is for.
    static let critical: Set<String> = [
        "launchd", "kernel_task", "WindowServer", "loginwindow", "Finder", "Dock",
        "SystemUIServer", "ControlCenter", "NotificationCenter", "Spotlight",
        "coreaudiod", "bluetoothd", "tccd", "securityd", "opendirectoryd",
        "distnoted", "cfprefsd", "runningboardd", "watchdogd", "logd", "notifyd",
        "launchservicesd", "hidd", "powerd", "configd", "mDNSResponder", "syslogd",
        "UserEventAgent", "coreservicesd", "iconservicesd", "pboard", "fontd",
        "diskarbitrationd", "universalaccessd", "backboardd",
    ]

    /// Real-time audio/video — throttling these stutters a live call or playback.
    /// The name can appear as a bundle segment ("zoom.us.app/…/aomhost"), so it may
    /// be followed by ".app" as well as a slash, space, or end of string. Without
    /// the optional ".app" the encoder helpers *inside* these bundles slip through
    /// — which is exactly the bug the JS version shipped with.
    static let mediaSafe = regex(
        #"(^|/)(Music|Spotify|VLC|Podcasts|zoom\.us|FaceTime|Microsoft Teams|Webex|OBS|QuickTime Player|Photo Booth)(\.app)?(/|$| )"#)

    /// Background agents QuickFast targets by name regardless of exact CPU.
    static let quickFastNames = [regex(#"claude"#), regex(#"cowork"#), regex(#"anthropic"#)]

    static let terminals: Set<String> = ["Terminal", "iTerm2", "iTerm", "Warp", "Alacritty",
                                         "kitty", "WezTerm", "wezterm-gui", "Ghostty", "Hyper", "Tabby"]

    /// May be throttled but never *suspended*. A cap stops and resumes its target,
    /// and freezing the terminal or the ssh session you're holding takes away the
    /// thing you'd use to undo it. `sshd` for the same reason on a remote login.
    static let neverCap: Set<String> = terminals.union(shells).union(["sshd", "ssh", "sudo"])
    static let shells: Set<String> = ["zsh", "bash", "sh", "fish", "tcsh", "csh", "dash",
                                      "login", "tmux", "screen", "script", "nohup", "env", "caffeinate", "sudo"]
    static let interpreters: Set<String> = ["node", "bun", "deno", "python", "python3",
                                            "python2", "ruby", "perl", "java", "osascript"]

    private static func regex(_ p: String) -> NSRegularExpression {
        // Patterns are compile-time literals; a throw here is a programmer error.
        try! NSRegularExpression(pattern: p, options: [.caseInsensitive])
    }

    static func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// Why this process may not be touched, or nil if it may.
    /// `manual` = the user clicked it directly, which relaxes the media guard
    /// (QuickFast and auto-tame must never surprise-throttle a call; an explicit
    /// click is not a surprise).
    static func ineligibleReason(_ p: ProcSample, manual: Bool, myUID: uid_t, selfPID: pid_t) -> String? {
        if p.pid == selfPID || p.pid == 0 { return "is ProcessX itself" }
        if p.uid != myUID { return "owned by another user (needs admin)" }
        if critical.contains(p.name) { return "protected system process" }
        if !manual && isMediaSafe(p.path) { return "media/call app (skipped automatically)" }
        return nil
    }

    /// `matches(mediaSafe, path)` memoised by path. The views ask for every
    /// visible row on every render; the path set is small and stable, so the
    /// regex runs once per distinct path. Bounded: cleared wholesale past 4096.
    private static let mediaMemoLock = NSLock()
    nonisolated(unsafe) private static var mediaMemo: [String: Bool] = [:]
    static func isMediaSafe(_ path: String) -> Bool {
        mediaMemoLock.lock()
        if let hit = mediaMemo[path] { mediaMemoLock.unlock(); return hit }
        mediaMemoLock.unlock()
        let v = matches(mediaSafe, path)
        mediaMemoLock.lock()
        if mediaMemo.count >= 4096 { mediaMemo.removeAll(keepingCapacity: true) }
        mediaMemo[path] = v
        mediaMemoLock.unlock()
        return v
    }

    /// Why this process may not be *quit*, or nil if it may.
    ///
    /// A different shape from `ineligibleReason`, because quitting is a different
    /// bargain. It is wider in one direction — a media app may be quit, since
    /// clicking Quit on Spotify is a decision, not a surprise, and the reason
    /// QuickFast skips media (it acts on its own) doesn't apply to a button you
    /// pressed. And it is narrower in another: `ancestors` are the processes
    /// ProcessX is running *inside* (the terminal that launched it, the shell
    /// under it), and ending one of those ends us mid-action, leaving whatever we
    /// had suspended suspended.
    static func quitIneligibleReason(_ p: ProcSample, myUID: uid_t, selfPID: pid_t,
                                     ancestors: Set<pid_t> = []) -> String? {
        if p.pid == selfPID || p.pid == 0 { return "it's ProcessX itself" }
        if ancestors.contains(p.pid) { return "ProcessX is running inside it" }
        if p.uid != myUID { return "owned by another user (needs admin)" }
        if critical.contains(p.name) { return "protected system process" }
        return nil
    }

    /// Basename with a leading `-` removed (`-zsh` → `zsh`), matching `ps`.
    static func strippedBase(_ nameOrPath: String) -> String {
        var b = (nameOrPath as NSString).lastPathComponent
        if b.hasPrefix("-") { b.removeFirst() }
        return b
    }

    /// `iTermServer-3.7.7`, `orca-terminal-host`, and the same names with a path
    /// or a leading dash. These sit between the terminal app and the shell, so
    /// they are not in `Policy.shells` and not inside `Something.app/`, but
    /// SIGSTOP on them freezes every session they host.
    static func isTerminalHelperName(_ nameOrPath: String) -> Bool {
        let b = strippedBase(nameOrPath).lowercased()
        if b == "orca-terminal-host" { return true }
        if b.hasPrefix("itermserver") { return true }
        return false
    }

    /// A process we must never SIGSTOP: a shell, a terminal, ssh, sudo, or a
    /// terminal helper. Descendants are refused separately — the helper itself
    /// has to be in this set or the duty cycle stops `iTermServer` directly.
    static func isNeverHardCap(_ nameOrPath: String) -> Bool {
        let base = strippedBase(nameOrPath)
        if neverCap.contains(nameOrPath) || neverCap.contains(base) { return true }
        if isTerminalHelperName(nameOrPath) { return true }
        return false
    }

    /// Interactive shell (`Policy.shells`, which includes login/tmux/screen) or
    /// a terminal helper. An ancestor in this set is a session holder: SIGSTOP
    /// of a descendant makes the holder take the tty back.
    static func isSessionHolder(_ p: ProcSample) -> Bool {
        if shells.contains(strippedBase(p.name)) || shells.contains(strippedBase(p.path)) { return true }
        if isTerminalHelperName(p.name) || isTerminalHelperName(p.path) { return true }
        return false
    }

    /// The terminal emulator, its helper, or the shell the user is typing into.
    /// QuickFast, auto-tame, and Slow Down must not deprioritise these. A job
    /// under them (node, claude) is a different process and stays eligible.
    static func isInteractiveSessionBinary(_ p: ProcSample) -> Bool {
        let names = [p.name, strippedBase(p.name), strippedBase(p.path)]
        for n in names {
            if shells.contains(n) || terminals.contains(n) || isTerminalHelperName(n) { return true }
        }
        if let app = Grouping.appName(of: p.path), terminals.contains(app) { return true }
        return false
    }

    /// Walk `ppid` through the full live sample, not just the group's own
    /// `procs`. Returns the session-holder ancestor, or nil. Caps the walk at
    /// 40 hops and stops on a cycle, the same bound `Grouping` uses.
    static func sessionHolderAncestor(of p: ProcSample, byPID: [pid_t: ProcSample]) -> ProcSample? {
        var cur = p.ppid
        var seen = Set<pid_t>()
        var hops = 0
        while hops < 40, cur > 1, seen.insert(cur).inserted, let parent = byPID[cur] {
            if isSessionHolder(parent) { return parent }
            cur = parent.ppid
            hops += 1
        }
        return nil
    }

    /// Slow Down is the safe alternative to a hard cap when it would not lag
    /// the session the user is typing in. The shell, the terminal emulator,
    /// and a terminal helper are not that alternative.
    static func slowDownIsSafe(_ p: ProcSample, myUID: uid_t, selfPID: pid_t) -> Bool {
        if isInteractiveSessionBinary(p) { return false }
        if ineligibleReason(p, manual: true, myUID: myUID, selfPID: selfPID) != nil { return false }
        return true
    }

    private static func slowDownMessage(_ holder: String) -> String {
        "it's a job of \(holder) in your terminal — a hard cap would make \(holder) "
            + "suspend it. Use Slow Down instead"
    }

    /// Why a whole *group* may not be capped, beyond its processes' own
    /// eligibility, or nil if it may.
    ///
    /// Decided here, at cap time, from the full sample. A shell
    /// (`Policy.shells`) or a terminal helper (`iTermServer*`,
    /// `orca-terminal-host`) between the terminal and the job is enough — the
    /// group can be `.cli`, `.app`, or `.daemon`. Grouping only records
    /// `jobControlShell` when the session root's parent is a shell, so an
    /// `iTermServer` or an IDE (`Cursor`, `Visual Studio Code`, `Orca Agents`)
    /// that folds the shell into the app group used to be hard-capped.
    ///
    /// The shell waits on its foreground job with `WUNTRACED`, so the first
    /// SIGSTOP of a duty cycle makes it print "suspended", take the terminal
    /// back and leave the job in the background — where a TUI then stops itself
    /// on `SIGTTOU`/`SIGTTIN` and stays stopped until you type `fg`. Slow Down
    /// (`PRIO_DARWIN_BG`) has no job-control side effects.
    ///
    /// `byPID` empty keeps the pre-1.2.11 fast path (`jobControlShell` only) so
    /// callers that have not sampled yet still refuse the Terminal → login →
    /// zsh case. Pass the live sample whenever you have it.
    static func capGroupRefusal(_ g: ProcGroup, byPID: [pid_t: ProcSample] = [:]) -> String? {
        if !byPID.isEmpty {
            for p in g.procs {
                if isNeverHardCap(p.name) || isNeverHardCap(p.path) { continue }
                if let holder = sessionHolderAncestor(of: p, byPID: byPID) {
                    return slowDownMessage(strippedBase(holder.path))
                }
            }
        }
        if g.kind == .cli, let shell = g.jobControlShell {
            return slowDownMessage(shell)
        }
        return nil
    }

    /// True when QuickFast or auto-tame must leave this process alone.
    ///
    /// Always: the terminal binary, a terminal helper, and the interactive
    /// shell. Those are the session, and `PRIO_DARWIN_BG` on them makes typing
    /// lag. A job under a shell is skipped only while that session is the one
    /// in front — a background `claude` in a terminal you are not using is
    /// still what QuickFast is for. Hard caps are a separate, stricter rule.
    static func skipsAutomaticThrottle(_ p: ProcSample, model: Model) -> Bool {
        if isInteractiveSessionBinary(p) { return true }
        if model.isFront(p.groupKey) { return true }
        if let holder = sessionHolderAncestor(of: p, byPID: model.byPID) {
            if model.isFront(holder.groupKey) { return true }
        }
        return false
    }

    /// Why this process may not be *capped*, or nil if it may.
    ///
    /// Strictly narrower than `ineligibleReason`, because a cap suspends rather
    /// than deprioritises. There is no `manual` escape hatch: an explicit click
    /// still doesn't get to freeze a live call, because unlike a priority change
    /// the damage (dropped audio, a timed-out socket) is not undone by restoring.
    /// `alreadyCapped` marks a process we are *currently* duty-cycling. It exists
    /// for exactly one reason: a capped process spends most of every period
    /// suspended, so re-checking eligibility on the next sample would read our own
    /// SIGSTOP as "someone else suspended it" and drop the process from its own
    /// cap — which silently deletes every cap a second or two after it is set.
    ///
    /// `byPID`, when supplied, refuses any descendant of a session holder even
    /// if the group-level check was not asked. Per-process targets cannot slip
    /// past a group miss.
    static func capIneligibleReason(_ p: ProcSample, myUID: uid_t, selfPID: pid_t,
                                    alreadyCapped: Bool = false,
                                    byPID: [pid_t: ProcSample] = [:]) -> String? {
        if let why = ineligibleReason(p, manual: false, myUID: myUID, selfPID: selfPID) { return why }
        if isNeverHardCap(p.name) || isNeverHardCap(p.path) {
            return "suspending it would freeze the session you'd undo it from"
        }
        // Controlling terminal, independent of the ancestry walk above and of
        // the name lists. A job with no shell in its parent chain is still
        // refused when the kernel says it has a controlling tty. Unknown is
        // refused too: a hard stop with no answer is not a safe stop.
        if let why = ControllingTerminal.explanation(
            state: p.controllingTerminal,
            offerSlowDown: slowDownIsSafe(p, myUID: myUID, selfPID: selfPID)
        ) {
            return why
        }
        if let holder = sessionHolderAncestor(of: p, byPID: byPID) {
            return slowDownMessage(strippedBase(holder.path))
        }
        if !alreadyCapped && p.isStopped { return "already suspended by something else" }
        return nil
    }

    /// How the Cap control should look. Uncap stays available even when the
    /// target has a controlling terminal, so a hold can still be released.
    struct CapControl: Equatable {
        enum Kind: Equatable {
            case enabled
            case disabledTerminal
            case disabledOther
            case uncap
        }
        var kind: Kind
        var explanation: String?
        /// True when the explanation tells the user Slow Down is safe.
        var offerSlowDown: Bool
        var accessibilityLabel: String
    }

    static func capControl(groupName: String, refusal: String?, capped: Bool) -> CapControl {
        if capped {
            return CapControl(kind: .uncap, explanation: nil, offerSlowDown: false,
                              accessibilityLabel: "Uncap \(groupName)")
        }
        guard let refusal else {
            return CapControl(kind: .enabled, explanation: nil, offerSlowDown: false,
                              accessibilityLabel: "Cap \(groupName)")
        }
        let terminal = ControllingTerminal.isTerminalRefusal(refusal)
        let offer = refusal.contains("Slow Down")
        return CapControl(
            kind: terminal ? .disabledTerminal : .disabledOther,
            explanation: refusal,
            offerSlowDown: offer,
            accessibilityLabel: terminal
                ? "Cap unavailable for \(groupName). \(refusal)"
                : "Cap unavailable for \(groupName). \(refusal)"
        )
    }
}
