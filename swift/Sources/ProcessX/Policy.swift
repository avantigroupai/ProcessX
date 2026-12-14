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
        if !manual && matches(mediaSafe, p.path) { return "media/call app (skipped automatically)" }
        return nil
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

    /// Why a whole *group* may not be capped, beyond its processes' own
    /// eligibility, or nil if it may.
    ///
    /// A terminal-hosted CLI session that is a shell's job is refused: the shell
    /// waits on its foreground job with `WUNTRACED`, so the first SIGSTOP of a
    /// duty cycle makes it print "suspended", take the terminal back and leave
    /// the job in the background — where a TUI (Claude Code, Codex, an editor)
    /// then stops itself on `SIGTTOU`/`SIGTTIN` and stays stopped until you type
    /// `fg`. Slow Down (`PRIO_DARWIN_BG`) has no job-control side effects.
    static func capGroupRefusal(_ g: ProcGroup) -> String? {
        if g.kind == .cli, let shell = g.jobControlShell {
            return "it's a job of \(shell) in your terminal — a hard cap would make \(shell) "
                + "suspend it. Use Slow Down instead"
        }
        return nil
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
    static func capIneligibleReason(_ p: ProcSample, myUID: uid_t, selfPID: pid_t,
                                    alreadyCapped: Bool = false) -> String? {
        if let why = ineligibleReason(p, manual: false, myUID: myUID, selfPID: selfPID) { return why }
        let base = (p.path as NSString).lastPathComponent
        if neverCap.contains(p.name) || neverCap.contains(base) {
            return "suspending it would freeze the session you'd undo it from"
        }
        if !alreadyCapped && p.isStopped { return "already suspended by something else" }
        return nil
    }
}
