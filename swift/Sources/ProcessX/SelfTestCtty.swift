import Darwin
import Foundation

extension SelfTest {
    /// Real controlling-terminal cases. The PTY jobs are this test's own
    /// children. Nothing here sends them SIGSTOP. The only processes the duty
    /// cycle may stop are the `absent` / `acquire` fixtures, which have called
    /// `setsid` and have no controlling terminal.
    @MainActor
    static func runControllingTerminalChecks(workDir: URL) {
        print("\n[controlling terminal] kernel ctty gate, UI state, and no SIGSTOP")
        let uid = getuid()
        let me = getpid()

        func row(_ name: String, _ path: String, _ pid: pid_t = 9001, _ ppid: pid_t = 1,
                 _ state: ControllingTerminal.State = .absent) -> ProcSample {
            var sample = ProcSample(pid: pid, ppid: ppid, uid: uid, name: name, path: path,
                                    rss: 1, priority: 26, cpuPct: 40)
            sample.controllingTerminal = state
            return sample
        }

        let nodePresent = row("node", "/opt/homebrew/bin/node", 9103, 1, .present)
        let whyPresent = Policy.capIneligibleReason(nodePresent, myUID: uid, selfPID: me)
        check("a controlling terminal refuses a hard cap with no shell ancestor",
              whyPresent?.contains("interrupt the shell and terminal input") == true, whyPresent ?? "allowed")
        check("that refusal offers Slow Down for an ordinary job",
              whyPresent?.contains("Slow Down") == true, whyPresent ?? "none")

        let control = Policy.capControl(groupName: "node", refusal: whyPresent, capped: false)
        check("Cap is the disabled grey state for a controlling terminal",
              control.kind == .disabledTerminal && control.offerSlowDown,
              "\(control.kind) offer=\(control.offerSlowDown)")
        check("the disabled Cap still has an accessible explanation",
              control.accessibilityLabel.contains("Cap unavailable for node")
                && control.explanation?.contains("interrupt the shell and terminal input") == true,
              control.accessibilityLabel)

        let held = Policy.capControl(groupName: "node", refusal: whyPresent, capped: true)
        check("Uncap stays available when the target has a controlling terminal",
              held.kind == .uncap && held.accessibilityLabel == "Uncap node", held.accessibilityLabel)

        let other = Policy.capControl(groupName: "Zoom", refusal: "it's a call", capped: false)
        check("a non-terminal refusal is not the grey terminal Cap",
              other.kind == .disabledOther && !other.offerSlowDown)
        check("an eligible group keeps an enabled Cap",
              Policy.capControl(groupName: "ffmpeg", refusal: nil, capped: false).kind == .enabled)

        var unknown = nodePresent
        unknown.controllingTerminal = .unknown
        let whyUnknown = Policy.capIneligibleReason(unknown, myUID: uid, selfPID: me)
        check("an unreadable controlling terminal refuses the hard cap",
              whyUnknown?.contains("could not be confirmed") == true, whyUnknown ?? "allowed")

        let zsh = row("zsh", "/bin/zsh", 9102, 1, .absent)
        var underShell = row("node", "/opt/homebrew/bin/node", 9103, 9102, .absent)
        let tree: [pid_t: ProcSample] = [9102: zsh, 9103: underShell]
        let ancestry = Policy.capIneligibleReason(underShell, myUID: uid, selfPID: me, byPID: tree)
        check("no controlling terminal still refuses a shell's job",
              ancestry?.contains("job of zsh") == true && ancestry?.contains("controlling terminal") != true,
              ancestry ?? "allowed")
        underShell.controllingTerminal = .present
        let cttyFirst = Policy.capIneligibleReason(underShell, myUID: uid, selfPID: me, byPID: tree)
        check("a shell job that also has a controlling terminal says so",
              cttyFirst?.contains("controlling terminal") == true && cttyFirst?.contains("Slow Down") == true,
              cttyFirst ?? "allowed")

        let shellItself = row("zsh", "/bin/zsh", 9102, 1, .present)
        let shellWhy = Policy.capIneligibleReason(shellItself, myUID: uid, selfPID: me)
        check("the shell itself is refused without offering Slow Down",
              shellWhy != nil && shellWhy?.contains("Slow Down") != true, shellWhy ?? "allowed")

        var terminalMiss: [String] = []
        for name in Policy.terminals.union(["iTermServer-3.5", "orca-terminal-host"]) {
            let sample = row(name, "/Applications/\(name).app/Contents/MacOS/\(name)", 8800, 1, .present)
            if Policy.capIneligibleReason(sample, myUID: uid, selfPID: me) == nil {
                terminalMiss.append(name)
            }
        }
        check("every terminal app and terminal helper is still refused",
              terminalMiss.isEmpty, terminalMiss.joined(separator: ", "))

        let ffmpeg = row("ffmpeg", "/opt/homebrew/bin/ffmpeg")
        let eligible = [nodePresent, ffmpeg].filter {
            Policy.capIneligibleReason($0, myUID: uid, selfPID: me) == nil
        }
        check("a mixed group leaves the process with no controlling terminal cappable",
              eligible.map(\.name) == ["ffmpeg"], eligible.map(\.name).joined(separator: ", "))
        check("a group whose every member has a controlling terminal has nobody to cap",
              [nodePresent, underShell].filter { Policy.capIneligibleReason($0, myUID: uid, selfPID: me) == nil }.isEmpty)

        let savedCaps = CapPersistence.url
        let labDir = workDir.appendingPathComponent("ctty-lab", isDirectory: true)
        try? FileManager.default.createDirectory(at: labDir, withIntermediateDirectories: true)
        CapPersistence.url = labDir.appendingPathComponent("caps.json")
        let capper = Capper()
        var livePIDs: [pid_t] = []
        defer {
            capper.clearAllSync()
            for pid in livePIDs {
                _ = kill(pid, SIGCONT)
                _ = kill(pid, SIGKILL)
            }
            CapPersistence.url = savedCaps
        }

        guard let bin = compileFixture(in: labDir) else {
            check("compile the controlling-terminal fixture", false, "cc failed")
            return
        }
        reapFixtures(bin)

        func stopped(_ pid: pid_t) -> Bool {
            processBSDInfo(of: pid)?.pbi_status == Sampler.stoppedStatus
        }
        func everStopped(_ pid: pid_t, over seconds: Double) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if stopped(pid) { return true }
                Thread.sleep(forTimeInterval: 0.02)
            }
            return false
        }
        func neverStopped(_ pid: pid_t, over seconds: Double) -> Bool {
            !everStopped(pid, over: seconds)
        }
        func target(of pid: pid_t) -> CapTarget {
            let info = processBSDInfo(of: pid)
            return CapTarget(pid: pid, path: executablePath(of: pid) ?? bin.path,
                             startedAtSec: info.map { UInt64($0.pbi_start_tvsec) } ?? 0,
                             startedAtUsec: info.map { UInt64($0.pbi_start_tvusec) } ?? 0)
        }
        func launch(_ mode: String, flag: URL? = nil) -> [String: String]? {
            let status = labDir.appendingPathComponent("\(mode)-\(UUID().uuidString).status")
            let proc = Process()
            proc.executableURL = bin
            proc.arguments = [mode, status.path] + (flag.map { [$0.path] } ?? [])
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do { try proc.run() } catch {
                check("launch \(mode)", false, "\(error)")
                return nil
            }
            proc.waitUntilExit()
            let end = Date().addingTimeInterval(3)
            while Date() < end {
                if let text = try? String(contentsOf: status, encoding: .utf8), text.contains("ready\n") {
                    var fields: [String: String] = [:]
                    for line in text.split(separator: "\n") {
                        let pair = line.split(separator: "=", maxSplits: 1).map(String.init)
                        if pair.count == 2 { fields[pair[0]] = pair[1] }
                    }
                    for key in ["pid", "fg", "bg"] {
                        if let raw = fields[key], let pid = pid_t(raw), pid > 0 { livePIDs.append(pid) }
                    }
                    return fields
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            check("\(mode) published its pid", false, "no status")
            reapFixtures(bin)
            return nil
        }

        guard let fg = launch("ctty-fg"), let fgPid = fg["pid"].flatMap(pid_t.init) else { return }
        check("foreground PTY job has a controlling terminal",
              ControllingTerminal.state(of: fgPid) == .present)
        // `proc_pidpath` is the identity production uses. The spawn URL can
        // differ (`/var` versus `/private/var`), and that mismatch is a
        // different-process refusal, not a controlling-terminal result.
        let fgKernel = executablePath(of: fgPid) ?? ""
        let fgDecision = ControllingTerminal.decision(
            pid: fgPid, path: fgKernel, startedAtSec: 0, startedAtUsec: 0)
        check("foreground PTY stdio is the tty and the gate still refuses",
              fg["isatty"] == "1" && fgDecision == .refuseTerminal,
              "isatty=\(fg["isatty"] ?? "nil") decision=\(fgDecision)")
        let fgInfo = processBSDInfo(of: fgPid)
        check("foreground job is the terminal's foreground group",
              fgInfo != nil && fgInfo?.pbi_pgid == fgInfo?.e_tpgid, "pgid=\(fgInfo?.pbi_pgid ?? 0) tpgid=\(fgInfo?.e_tpgid ?? 0)")
        capper.set(key: "ctty-fg", name: "fixture", percent: 20, targets: [target(of: fgPid)])
        check("a foreground PTY job is never admitted and never stopped",
              capperSettledEmpty(capper) && neverStopped(fgPid, over: 1.2))
        if let report = AgentCLI.hardCapReport(target: "\(fgPid)") {
            let row = report.results.first
            check("CLI cap reports the refusal and sends no signal",
                  report.applied == false && report.signaled == false && row?.signaled == false
                    && row?.refused == true
                    && row?.reason?.contains("interrupt the shell and terminal input") == true
                    && row?.offerSlowDown == true,
                  row?.reason ?? "no row")
        } else {
            check("CLI cap reports the refusal and sends no signal", false, "no report")
        }
        let storeURL = labDir.appendingPathComponent("throttles.json")
        let store = ThrottleStore(url: storeURL)
        if case .success(let slowed) = AgentCLI.applyThrottle(target: "\(fgPid)", slow: true, store: store) {
            check("Slow Down still applies to a controlling-terminal job",
                  slowed.changed && slowed.protectedSkipped.isEmpty && !stopped(fgPid),
                  "changed=\(slowed.changed) stopped=\(stopped(fgPid))")
            _ = AgentCLI.applyThrottle(target: "\(fgPid)", slow: false, store: store)
        } else {
            check("Slow Down still applies to a controlling-terminal job", false, "throttle failed")
        }
        let monitor = Monitor()
        monitor.tick()
        if let key = monitor.model.byPID[fgPid]?.groupKey, let group = monitor.model.group(for: key) {
            let exclusive = group.procs.allSatisfy { ControllingTerminal.state(of: $0.pid) == .present }
            if exclusive {
                let refusal = monitor.computeCapRefusal(group)
                check("the live group refusal explains the controlling terminal",
                      ControllingTerminal.isTerminalRefusal(refusal), refusal ?? "allowed")
                monitor.capFromAlert(key: key)
                check("a stale Cap action warns and does not suspend",
                      monitor.lastMessage?.contains("interrupt the shell and terminal input") == true
                        && !monitor.isCapped(key) && !stopped(fgPid),
                      monitor.lastMessage ?? "no message")
            } else {
                check("the live group refusal explains the controlling terminal", false,
                      "grouped with a process that has no controlling terminal (\(group.name))")
            }
        } else {
            check("the foreground fixture is in the process table", false)
        }

        guard let redirected = launch("ctty-null"), let nullPid = redirected["pid"].flatMap(pid_t.init) else { return }
        check("redirected stdio does not clear a controlling terminal",
              redirected["isatty"] == "0" && ControllingTerminal.state(of: nullPid) == .present,
              "isatty=\(redirected["isatty"] ?? "nil")")
        capper.set(key: "ctty-null", name: "fixture", percent: 20, targets: [target(of: nullPid)])
        check("a redirected PTY job is never stopped",
              capperSettledEmpty(capper, key: "ctty-null") && neverStopped(nullPid, over: 1.2))

        guard let bg = launch("ctty-bg"),
              let lead = bg["fg"].flatMap(pid_t.init),
              let back = bg["bg"].flatMap(pid_t.init) else { return }
        let leadInfo = processBSDInfo(of: lead)
        let backInfo = processBSDInfo(of: back)
        check("a background job on the same terminal still has a controlling terminal",
              ControllingTerminal.state(of: lead) == .present
                && ControllingTerminal.state(of: back) == .present
                && leadInfo?.pbi_pgid != backInfo?.pbi_pgid,
              "fg=\(leadInfo?.pbi_pgid ?? 0) bg=\(backInfo?.pbi_pgid ?? 0)")
        capper.set(key: "ctty-bg", name: "fixture", percent: 20,
                   targets: [target(of: lead), target(of: back)])
        var bgStopped = false
        let bgEnd = Date().addingTimeInterval(1.2)
        while Date() < bgEnd {
            if stopped(lead) || stopped(back) { bgStopped = true; break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        check("neither foreground nor background PTY member is stopped", !bgStopped)

        guard let alone = launch("absent"), let freePid = alone["pid"].flatMap(pid_t.init) else { return }
        let freeInfo = processBSDInfo(of: freePid)
        check("setsid with redirected stdio has no controlling terminal",
              alone["isatty"] == "0" && ControllingTerminal.state(of: freePid) == .absent
                && freeInfo?.e_tdev == ControllingTerminal.noDevice,
              "state=\(ControllingTerminal.state(of: freePid))")
        let freeKernel = executablePath(of: freePid) ?? ""
        let freeDecision = ControllingTerminal.decision(
            pid: freePid, path: freeKernel,
            startedAtSec: freeInfo.map { UInt64($0.pbi_start_tvsec) } ?? 0,
            startedAtUsec: freeInfo.map { UInt64($0.pbi_start_tvusec) } ?? 0)
        check("the kernel allows a hard cap of that detached process",
              freeDecision == .allow, "decision=\(freeDecision)")
        if let freeReport = AgentCLI.hardCapReport(target: "\(freePid)") {
            check("CLI cap does not invent a controlling-terminal refusal",
                  freeReport.signaled == false
                    && freeReport.results.first?.controllingTerminal == "absent"
                    && freeReport.results.first?.reason?.contains("controlling terminal") != true,
                  freeReport.results.first?.reason ?? "allowed")
        } else {
            check("CLI cap does not invent a controlling-terminal refusal", false, "no report")
        }
        let stale = target(of: freePid)
        let reused = CapTarget(pid: stale.pid, path: stale.path,
                               startedAtSec: stale.startedAtSec &- 1, startedAtUsec: stale.startedAtUsec)
        check("a reused pid is not signalled",
              ControllingTerminal.decision(pid: reused.pid, path: reused.path,
                                           startedAtSec: reused.startedAtSec,
                                           startedAtUsec: reused.startedAtUsec) == .refuseIdentity
                && !stopped(freePid))
        capper.set(key: "stale", name: "fixture", percent: 20, targets: [reused])
        check("the wrong start time is never stopped",
              capperSettledEmpty(capper, key: "stale") && neverStopped(freePid, over: 0.6))

        capper.clearAllSync()
        capper.set(key: "absent", name: "fixture", percent: 20, targets: [target(of: freePid)])
        check("a detached process with no controlling terminal can still be hard-capped",
              everStopped(freePid, over: 3.0))
        capper.clear("absent")
        Thread.sleep(forTimeInterval: 0.3)
        check("uncap releases the hold this tool owns", !stopped(freePid))

        guard let nulled = launch("ctty-null"), let mixCtty = nulled["pid"].flatMap(pid_t.init),
              let otherFree = launch("absent"), let mixFree = otherFree["pid"].flatMap(pid_t.init) else { return }
        capper.set(key: "mixed", name: "fixture", percent: 20,
                   targets: [target(of: mixCtty), target(of: mixFree)])
        var freeSawStop = false
        var cttySawStop = false
        let mixEnd = Date().addingTimeInterval(3)
        while Date() < mixEnd {
            if stopped(mixFree) { freeSawStop = true }
            if stopped(mixCtty) { cttySawStop = true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        check("a mixed cap stops only the member with no controlling terminal",
              freeSawStop && !cttySawStop, "freeStopped=\(freeSawStop) cttyStopped=\(cttySawStop)")
        capper.clear("mixed")

        let flag = labDir.appendingPathComponent("acquire.flag")
        try? FileManager.default.removeItem(at: flag)
        guard let spinning = launch("acquire", flag: flag), let spinPid = spinning["pid"].flatMap(pid_t.init) else { return }
        check("the acquire fixture starts with no controlling terminal",
              ControllingTerminal.state(of: spinPid) == .absent && spinning["acquired"] == "0")
        capper.set(key: "acquire", name: "fixture", percent: 40, targets: [target(of: spinPid)])
        let engaged = everStopped(spinPid, over: 3)
        check("the acquire fixture is hard-capped before it gains a terminal", engaged)
        if engaged {
            FileManager.default.createFile(atPath: flag.path, contents: Data("x".utf8))
            var gained = false
            let gainEnd = Date().addingTimeInterval(6)
            while Date() < gainEnd {
                if ControllingTerminal.state(of: spinPid) == .present { gained = true; break }
                Thread.sleep(forTimeInterval: 0.05)
            }
            check("the fixture can acquire a controlling terminal during a run window", gained)
            let releaseEnd = Date().addingTimeInterval(1.5)
            while Date() < releaseEnd && stopped(spinPid) {
                Thread.sleep(forTimeInterval: 0.05)
            }
            Thread.sleep(forTimeInterval: 0.3)
            check("a process that gains a controlling terminal is not left stopped",
                  gained && !stopped(spinPid), "state=\(ControllingTerminal.state(of: spinPid)) stopped=\(stopped(spinPid))")
        } else {
            check("the fixture can acquire a controlling terminal during a run window", false, "cap never engaged")
            check("a process that gains a controlling terminal is not left stopped", false, "cap never engaged")
        }
        capper.clear("acquire")

        let dead = freePid
        _ = kill(dead, SIGCONT)
        _ = kill(dead, SIGKILL)
        Thread.sleep(forTimeInterval: 0.1)
        let deadDecision = ControllingTerminal.decision(pid: dead, path: bin.path, startedAtSec: 1, startedAtUsec: 1)
        check("a dead or unreadable pid refuses the hard stop and is not continued",
              deadDecision == .refuseUnknown || deadDecision == .refuseIdentity)
        check("pid 0 is unknown and blocks a hard stop",
              ControllingTerminal.blocksHardStop(ControllingTerminal.decision(pid: 0, path: "", startedAtSec: 0, startedAtUsec: 0)))
    }

    private static func capperSettledEmpty(_ capper: Capper, key: String? = nil) -> Bool {
        // `set` is async on the cap queue. An immediate empty snapshot is not
        // yet a refusal.
        Thread.sleep(forTimeInterval: 0.25)
        let end = Date().addingTimeInterval(0.6)
        while Date() < end {
            let snap = capper.snapshot()
            let hit = key == nil ? snap.isEmpty : !snap.contains { $0.key == key }
            if hit { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let snap = capper.snapshot()
        if let key { return !snap.contains { $0.key == key } }
        return snap.isEmpty
    }

    private static func compileFixture(in dir: URL) -> URL? {
        let source = dir.appendingPathComponent("px-ctty-fixture.c")
        let bin = dir.appendingPathComponent("px-ctty-fixture")
        let program = #"""
        #include <errno.h>
        #include <fcntl.h>
        #include <signal.h>
        #include <stdio.h>
        #include <stdlib.h>
        #include <string.h>
        #include <unistd.h>
        #include <sys/ioctl.h>
        #include <util.h>

        static volatile unsigned sink;

        static void spin_slice(void) {
            unsigned i;
            for (i = 0; i < 200000u; i++) sink += i;
        }

        static void detach(void) {
            pid_t pid = fork();
            if (pid < 0) _exit(9);
            if (pid > 0) _exit(0);
            if (setsid() < 0) _exit(10);
        }

        static int acquire_ctty(int dup_stdio) {
            int master = -1, slave = -1;
            if (openpty(&master, &slave, NULL, NULL, NULL) != 0) return -1;
            if (ioctl(slave, TIOCSCTTY, 0) != 0 && errno != EPERM) return -1;
            if (dup_stdio) {
                dup2(slave, STDIN_FILENO);
                dup2(slave, STDOUT_FILENO);
                dup2(slave, STDERR_FILENO);
            } else {
                int devnull = open("/dev/null", O_RDWR);
                if (devnull >= 0) {
                    dup2(devnull, STDIN_FILENO);
                    dup2(devnull, STDOUT_FILENO);
                    dup2(devnull, STDERR_FILENO);
                    if (devnull > 2) close(devnull);
                }
            }
            return 0;
        }

        static void publish(const char *path, const char *text) {
            char tmp[4096];
            FILE *f;
            snprintf(tmp, sizeof tmp, "%s.tmp", path);
            f = fopen(tmp, "w");
            if (!f) return;
            fputs(text, f);
            fflush(f);
            fsync(fileno(f));
            fclose(f);
            rename(tmp, path);
        }

        int main(int argc, char **argv) {
            const char *mode;
            const char *status;
            char buf[512];
            signal(SIGTTOU, SIG_IGN);
            signal(SIGTTIN, SIG_IGN);
            signal(SIGTSTP, SIG_IGN);
            if (argc < 3) return 2;
            mode = argv[1];
            status = argv[2];
            detach();

            if (strcmp(mode, "absent") == 0) {
                int devnull = open("/dev/null", O_RDWR);
                if (devnull >= 0) {
                    dup2(devnull, 0); dup2(devnull, 1); dup2(devnull, 2);
                    if (devnull > 2) close(devnull);
                }
                snprintf(buf, sizeof buf, "ready\nmode=absent\npid=%d\nisatty=%d\nacquired=0\n",
                         getpid(), isatty(STDOUT_FILENO));
                publish(status, buf);
                for (;;) spin_slice();
            }

            if (strcmp(mode, "ctty-fg") == 0 || strcmp(mode, "ctty-null") == 0) {
                if (acquire_ctty(strcmp(mode, "ctty-fg") == 0) != 0) return 3;
                snprintf(buf, sizeof buf, "ready\nmode=%s\npid=%d\npgid=%d\nisatty=%d\n",
                         mode, getpid(), (int)getpgid(0), isatty(STDOUT_FILENO));
                publish(status, buf);
                for (;;) spin_slice();
            }

            if (strcmp(mode, "ctty-bg") == 0) {
                pid_t child;
                if (acquire_ctty(0) != 0) return 3;
                child = fork();
                if (child < 0) return 4;
                if (child == 0) {
                    if (setpgid(0, 0) != 0) _exit(5);
                    for (;;) spin_slice();
                }
                setpgid(child, child);
                snprintf(buf, sizeof buf, "ready\nmode=ctty-bg\nfg=%d\nfg_pgid=%d\nbg=%d\nbg_pgid=%d\n",
                         getpid(), (int)getpgid(0), child, (int)getpgid(child));
                publish(status, buf);
                for (;;) spin_slice();
            }

            if (strcmp(mode, "acquire") == 0) {
                const char *flag;
                int devnull;
                if (argc < 4) return 2;
                flag = argv[3];
                devnull = open("/dev/null", O_RDWR);
                if (devnull >= 0) {
                    dup2(devnull, 0); dup2(devnull, 1); dup2(devnull, 2);
                    if (devnull > 2) close(devnull);
                }
                snprintf(buf, sizeof buf, "ready\nmode=acquire\npid=%d\nisatty=0\nacquired=0\n", getpid());
                publish(status, buf);
                while (access(flag, F_OK) != 0) spin_slice();
                if (acquire_ctty(0) != 0) _exit(6);
                snprintf(buf, sizeof buf, "ready\nmode=acquire\npid=%d\nisatty=%d\nacquired=1\n",
                         getpid(), isatty(STDOUT_FILENO));
                publish(status, buf);
                for (;;) spin_slice();
            }
            return 2;
        }
        """#
        do {
            try program.write(to: source, atomically: true, encoding: .utf8)
        } catch {
            return nil
        }
        let cc = Process()
        cc.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        cc.arguments = ["-O2", "-o", bin.path, source.path]
        cc.standardOutput = FileHandle.nullDevice
        cc.standardError = FileHandle.nullDevice
        do { try cc.run() } catch { return nil }
        cc.waitUntilExit()
        return cc.terminationStatus == 0 ? bin : nil
    }

    /// SIGKILL fixtures left by an earlier failed run. Matched by executable
    /// path, then continued first so a held child actually dies.
    private static func reapFixtures(_ bin: URL) {
        let finder = Process()
        finder.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        finder.arguments = ["-f", bin.path]
        let pipe = Pipe()
        finder.standardOutput = pipe
        finder.standardError = FileHandle.nullDevice
        guard (try? finder.run()) != nil else { return }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        finder.waitUntilExit()
        let pids = String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { pid_t($0) }
        for pid in pids where executablePath(of: pid) == bin.path {
            _ = kill(pid, SIGCONT)
            _ = kill(pid, SIGKILL)
        }
    }
}
