import Darwin
import Foundation
import ProcessXShims

/// `ProcessX --cap-crash-test <trap|overflow> <target-pid>` — a self-test child
/// that publishes `target-pid` in the emergency table, arms the real fatal-signal
/// handlers and then crashes the way ProcessX would really crash.
///
/// Before arming, it installs a "previous" handler that `_exit(42)`s, so the
/// emergency handler's chain-to-previous path is exercised and no crash report
/// is written for a deliberate crash.
enum CapCrashTest {
    static func run(kind: String, target: pid_t) -> Never {
        let exitQuietly: @convention(c) (Int32) -> Void = { _ in _exit(42) }
        var sa = sigaction()
        sa.__sigaction_u.__sa_handler = exitQuietly
        sigemptyset(&sa.sa_mask)
        sa.sa_flags = SA_ONSTACK
        for sig in [SIGTRAP, SIGILL, SIGSEGV, SIGBUS] { sigaction(sig, &sa, nil) }

        CapEmergency.set([target])
        CapEmergency.install()

        switch kind {
        case "trap":
            // A Swift runtime trap: arm64 `brk` -> SIGTRAP, x86_64 `ud2` -> SIGILL.
            let value: Int? = CommandLine.arguments.count > 1_000 ? 1 : nil
            print(value!)
        case "overflow":
            px_cap_test_stack_overflow()
        default:
            break
        }
        exit(1)   // the crash did not happen
    }
}

extension SelfTest {
    /// Fixes from the v1.2.9 kernel review (shipped in 1.2.10), each asserted
    /// against real processes and real syscalls.
    @MainActor
    static func runKernelReviewFixes() {
        func stopped(_ pid: pid_t) -> Bool {
            processBSDInfo(of: pid)?.pbi_status == Sampler.stoppedStatus
        }
        func everStopped(_ pid: pid_t, over seconds: Double) -> Bool {
            for _ in 0..<Int(seconds / 0.02) {
                if stopped(pid) { return true }
                Thread.sleep(forTimeInterval: 0.02)
            }
            return false
        }
        func sleeper(_ seconds: String = "60") -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sleep")
            p.arguments = [seconds]
            return p
        }
        func burner() -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/yes")
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            return p
        }
        func target(_ p: Process) -> CapTarget {
            let pid = p.processIdentifier
            let info = processBSDInfo(of: pid)
            return CapTarget(pid: pid, path: executablePath(of: pid) ?? "",
                             startedAtSec: info.map { UInt64($0.pbi_start_tvsec) } ?? 0,
                             startedAtUsec: info.map { UInt64($0.pbi_start_tvusec) } ?? 0)
        }
        func pgrep(_ args: [String]) -> Set<pid_t> {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            p.arguments = args
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return [] }
            let out = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return Set(String(decoding: out, as: UTF8.self).split(separator: "\n").compactMap { pid_t($0) })
        }
        let me = Bundle.main.executableURL?.path ?? executablePath(of: getpid()) ?? ""
        let savedCapsURL = CapPersistence.url
        let workDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("processx-selftest-1210-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer {
            CapPersistence.url = savedCapsURL
            Capper.guardianExecutableOverride = nil
            AsysBridge.stateDirOverride = nil
            CapEmergency.set([])
            try? FileManager.default.removeItem(at: workDir)
        }

        // ------------------------------------------------------------------ P1-1
        print("\n[job control] a shell's terminal job is never hard-capped (P1-1)")
        do {
            let uid = getuid()
            func s(_ pid: pid_t, _ ppid: pid_t, _ path: String) -> ProcSample {
                ProcSample(pid: pid, ppid: ppid, uid: uid, name: (path as NSString).lastPathComponent,
                           path: path, rss: 1, priority: 31, cpuPct: 50)
            }
            let terminal = "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"
            let jobTree = [s(9100, 1, terminal), s(9101, 9100, "/usr/bin/login"), s(9102, 9101, "/bin/zsh"),
                           s(9103, 9102, "/opt/homebrew/bin/node"), s(9104, 9103, "/opt/homebrew/bin/rg")]
            let m = Grouping.build(procs: jobTree, frontPID: nil, myUID: uid)
            let g = m.byPID[9103].flatMap { m.group(for: $0.groupKey) }
            check("CLI under zsh is a cli group with its job-control shell recorded",
                  g?.kind == .cli && g?.jobControlShell == "zsh", "shell=\(g?.jobControlShell ?? "nil")")
            check("cap refused for a shell's job, steering to Slow Down",
                  g.map { Policy.capGroupRefusal($0, byPID: m.byPID)?.contains("Slow Down") == true } == true,
                  g.flatMap { Policy.capGroupRefusal($0, byPID: m.byPID) } ?? "allowed")
            check("the job's children share the refused group",
                  m.byPID[9104]?.groupKey == m.byPID[9103]?.groupKey)
            check("the node itself is refused, not only the group",
                  m.byPID[9103].map {
                      Policy.capIneligibleReason($0, myUID: uid, selfPID: 1, byPID: m.byPID)?.contains("Slow Down") == true
                  } == true)

            let direct = [s(9200, 1, terminal), s(9201, 9200, "/opt/homebrew/bin/node")]
            let m2 = Grouping.build(procs: direct, frontPID: nil, myUID: uid)
            let g2 = m2.byPID[9201].flatMap { m2.group(for: $0.groupKey) }
            check("a session the terminal runs directly (no shell) stays cappable",
                  g2?.kind == .cli && g2?.jobControlShell == nil
                  && g2.map { Policy.capGroupRefusal($0, byPID: m2.byPID) == nil } == true
                  && m2.byPID[9201].map { Policy.capIneligibleReason($0, myUID: uid, selfPID: 1, byPID: m2.byPID) == nil } == true)
            let app = [s(9300, 1, "/Applications/Slack.app/Contents/MacOS/Slack")]
            let m3 = Grouping.build(procs: app, frontPID: nil, myUID: uid)
            check("an ordinary app group is unaffected",
                  m3.groups.first.map { Policy.capGroupRefusal($0, byPID: m3.byPID) == nil } == true)

            // v1.2.11: the refusal is decided from the full sample at cap time.
            // `jobControlShell` stays nil when a non-shell helper (iTermServer)
            // or an IDE sits between the terminal and the shell.
            func rows(_ spec: [(pid_t, pid_t, String)]) -> [ProcSample] {
                spec.map { s($0.0, $0.1, $0.2) }
            }
            func refusal(_ spec: [(pid_t, pid_t, String)], job: pid_t, front: pid_t? = nil) -> (group: String?, per: String?, model: Model) {
                let model = Grouping.build(procs: rows(spec), frontPID: front, myUID: uid)
                let g = model.byPID[job].flatMap { model.group(for: $0.groupKey) }
                let why = g.flatMap { Policy.capGroupRefusal($0, byPID: model.byPID) }
                let per = model.byPID[job].flatMap {
                    Policy.capIneligibleReason($0, myUID: uid, selfPID: 1, byPID: model.byPID)
                }
                return (why, per, model)
            }
            let iterm = "/Applications/iTerm.app/Contents/MacOS/iTerm2"
            let server = "/Applications/iTerm.app/Contents/MacOS/iTermServer-3.7.7"
            let itermTree: [(pid_t, pid_t, String)] = [
                (8100, 1, iterm), (8101, 8100, server), (8102, 8101, "/usr/bin/login"),
                (8103, 8102, "/bin/zsh"), (8104, 8103, "/opt/homebrew/bin/node"),
            ]
            let itermNo = refusal(itermTree, job: 8104)
            check("iTerm2 → iTermServer → login → zsh → node refuses a hard cap",
                  itermNo.group?.contains("Slow Down") == true && itermNo.per?.contains("Slow Down") == true,
                  "group=\(itermNo.group ?? "allowed") per=\(itermNo.per ?? "allowed")")
            check("iTermServer itself is never SIGSTOP'd",
                  itermNo.model.byPID[8101].map {
                      Policy.capIneligibleReason($0, myUID: uid, selfPID: 1, byPID: itermNo.model.byPID) != nil
                  } == true)

            let cursorNo = refusal([
                (8200, 1, "/Applications/Cursor.app/Contents/MacOS/Cursor"),
                (8201, 8200, "/bin/zsh"),
                (8202, 8201, "/opt/homebrew/bin/node"),
            ], job: 8202)
            check("Cursor.app → zsh → node refuses a hard cap",
                  cursorNo.group?.contains("Slow Down") == true && cursorNo.per?.contains("Slow Down") == true,
                  "group=\(cursorNo.group ?? "allowed")")

            let codeNo = refusal([
                (8300, 1, "/Applications/Visual Studio Code.app/Contents/MacOS/Code"),
                (8301, 8300, "/bin/zsh"),
                (8302, 8301, "/usr/local/bin/claude"),
            ], job: 8302)
            check("Visual Studio Code.app → zsh → claude refuses a hard cap",
                  codeNo.group?.contains("Slow Down") == true && codeNo.per?.contains("Slow Down") == true,
                  "group=\(codeNo.group ?? "allowed")")

            let orcaNo = refusal([
                (8400, 1, "/Applications/Orca Agents.app/Contents/MacOS/Orca Agents"),
                (8401, 8400, "/Applications/Orca Agents.app/Contents/MacOS/orca-terminal-host"),
                (8402, 8401, "/bin/zsh"),
                (8403, 8402, "/opt/homebrew/bin/node"),
            ], job: 8403)
            check("Orca Agents → orca-terminal-host → zsh → node refuses a hard cap",
                  orcaNo.group?.contains("Slow Down") == true && orcaNo.per?.contains("Slow Down") == true,
                  "group=\(orcaNo.group ?? "allowed")")
            check("orca-terminal-host itself is never SIGSTOP'd",
                  orcaNo.model.byPID[8401].map {
                      Policy.isNeverHardCap($0.path) && Policy.capIneligibleReason($0, myUID: uid, selfPID: 1) != nil
                  } == true)

            let zedNo = refusal([
                (8500, 1, "/Applications/Zed.app/Contents/MacOS/Zed"),
                (8501, 8500, "/bin/zsh"),
                (8502, 8501, "/opt/homebrew/bin/node"),
            ], job: 8502)
            check("Zed.app → zsh → node refuses a hard cap",
                  zedNo.group?.contains("Slow Down") == true,
                  "group=\(zedNo.group ?? "allowed")")

            for (name, path) in [
                ("Warp", "/Applications/Warp.app/Contents/MacOS/Warp"),
                ("Alacritty", "/Applications/Alacritty.app/Contents/MacOS/Alacritty"),
                ("kitty", "/Applications/kitty.app/Contents/MacOS/kitty"),
                ("WezTerm", "/Applications/WezTerm.app/Contents/MacOS/wezterm-gui"),
                ("Ghostty", "/Applications/Ghostty.app/Contents/MacOS/Ghostty"),
            ] {
                let no = refusal([
                    (8600, 1, path), (8601, 8600, "/bin/zsh"), (8602, 8601, "/opt/homebrew/bin/node"),
                ], job: 8602)
                check("\(name) → zsh → node refuses a hard cap",
                      no.group?.contains("Slow Down") == true, "group=\(no.group ?? "allowed")")
                check("auto-tame skips the \(name) binary",
                      no.model.byPID[8600].map { Policy.skipsAutomaticThrottle($0, model: no.model) } == true)
            }

            let chrome = refusal([
                (8700, 1, "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"),
                (8701, 8700, "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper"),
            ], job: 8701)
            check("a browser helper with no shell ancestor stays cappable",
                  chrome.group == nil && chrome.per == nil,
                  "group=\(chrome.group ?? "nil") per=\(chrome.per ?? "nil")")
            let batch = refusal([(8800, 1, "/usr/bin/yes")], job: 8800)
            check("a standalone batch worker with no shell ancestor stays cappable",
                  batch.group == nil && batch.per == nil,
                  "group=\(batch.group ?? "nil") per=\(batch.per ?? "nil")")

            let front = refusal(itermTree, job: 8104, front: 8100)
            check("QuickFast/auto-tame skip a job in the front terminal",
                  front.model.byPID[8104].map { Policy.skipsAutomaticThrottle($0, model: front.model) } == true)
            check("QuickFast/auto-tame skip the shell and iTermServer",
                  front.model.byPID[8103].map { Policy.skipsAutomaticThrottle($0, model: front.model) } == true
                  && front.model.byPID[8101].map { Policy.skipsAutomaticThrottle($0, model: front.model) } == true)
            let back = refusal(itermTree, job: 8104, front: nil)
            check("a background terminal job can still be Slowed (not hard-capped)",
                  back.model.byPID[8104].map { !Policy.skipsAutomaticThrottle($0, model: back.model) } == true
                  && back.model.byPID[8103].map { Policy.skipsAutomaticThrottle($0, model: back.model) } == true)
            check("a background browser helper can still be QuickFast'd",
                  chrome.model.byPID[8701].map { !Policy.skipsAutomaticThrottle($0, model: chrome.model) } == true)
        }

        // ------------------------------------------------------------------- M1
        print("\n[alt stack] long-lived queues and new threads have an emergency stack (M1)")
        CapEmergency.install()
        check("the installing thread has an alt stack", CapEmergency.callingThreadHasAltStack())
        check("a pthread created after install already has an alt stack",
              CapEmergency.probeNewThread() == 1, "probe=\(CapEmergency.probeNewThread())")
        let altCapper = Capper()
        altCapper.armEmergencyAltStack()
        check("processx.cap worker has an alt stack", altCapper.workerHasAltStack())
        Audit.armEmergencyAltStack()
        check("processx.audit worker has an alt stack", Audit.workerHasAltStack())

        // ------------------------------------------------------------------ P1-2
        print("\n[guardian name] killall/pkill ProcessX must not take the guardian down (P1-2)")
        do {
            // From a .app, test the helper that actually ships (no override).
            // Never a copy of the main executable there: a hardened Developer
            // ID main executable copied out of its bundle is SIGKILLed by code
            // signing at exec, so the copy would test nothing real. From a bare
            // `swift build` binary there is no helper, so copy ourselves under
            // the helper's name, which is what bundle.sh does.
            let bundled = Bundle.main.bundleURL.pathExtension == "app"
            if !bundled {
                let helper = workDir.appendingPathComponent(CapGuardian.helperName)
                try FileManager.default.copyItem(atPath: me, toPath: helper.path)
                Capper.guardianExecutableOverride = helper.path
            }
            CapPersistence.url = workDir.appendingPathComponent("caps-guardname.json")
            let hog = burner()
            try hog.run()
            Thread.sleep(forTimeInterval: 0.3)
            let capper = Capper()
            capper.set(key: "guardname", name: "yes", percent: 50, targets: [target(hog)])
            var gpid: pid_t = 0
            for _ in 0..<50 where gpid == 0 {
                Thread.sleep(forTimeInterval: 0.05)
                gpid = capper.currentGuardianPid
            }
            check("guardian spawned", gpid > 0)
            Thread.sleep(forTimeInterval: 0.3)
            let comm = processBSDInfo(of: gpid).map { info in
                withUnsafeBytes(of: info.pbi_comm) { Sampler.commString(from: $0) }
            } ?? ""
            // Each match-set check also requires the guardian to be alive: a dead
            // guardian is trivially absent from pgrep and must not pass.
            let alive = gpid > 0 && kill(gpid, 0) == 0
            check("guardian alive after spawn", alive)
            check("guardian p_comm is not ProcessX", comm == "processx-capgua", "p_comm=\(comm)")
            check("`killall`/`pkill -x ProcessX` match set excludes the guardian",
                  alive && !pgrep(["-x", "ProcessX"]).contains(gpid))
            check("`pkill -f ProcessX` match set excludes the guardian (list path is in env, not argv)",
                  alive && !pgrep(["-f", "ProcessX"]).contains(gpid))
            check("guardian still alive and guarding", kill(gpid, 0) == 0)
            capper.clear("guardname")
            var gone = false
            for _ in 0..<60 where !gone {
                Thread.sleep(forTimeInterval: 0.05)
                gone = kill(gpid, 0) != 0
            }
            check("guardian stopped and reaped once the last cap is gone", gone,
                  "status=\(processBSDInfo(of: gpid).map { String($0.pbi_status) } ?? "none")")
            hog.terminate()
            Capper.guardianExecutableOverride = nil

            if Bundle.main.bundleURL.pathExtension == "app" {
                let resolved = Capper.guardianExecutable()
                check("bundled app ships Contents/Helpers/processx-capguard",
                      resolved?.distinctName == true && resolved?.path.hasSuffix("Contents/Helpers/processx-capguard") == true,
                      resolved?.path ?? "none")
            } else {
                skip("bundled app ships Contents/Helpers/processx-capguard", "not running from ProcessX.app")
            }
        } catch {
            check("guardian name round-trip", false, "\(error)")
        }

        // ------------------------------------------------------------------ P1-3
        print("\n[fatal signals] Swift traps and stack overflow still resume (P1-3)")
        for kind in ["trap", "overflow"] {
            let victim = sleeper()
            do {
                try victim.run()
                let vpid = victim.processIdentifier
                _ = kill(vpid, SIGSTOP)
                Thread.sleep(forTimeInterval: 0.1)
                let crasher = Process()
                crasher.executableURL = URL(fileURLWithPath: me)
                crasher.arguments = ["--cap-crash-test", kind, String(vpid)]
                crasher.standardOutput = FileHandle.nullDevice
                crasher.standardError = FileHandle.nullDevice
                try crasher.run()
                crasher.waitUntilExit()
                check("\(kind): crash child died through the chained previous handler",
                      crasher.terminationReason == .exit && crasher.terminationStatus == 42,
                      "reason=\(crasher.terminationReason.rawValue) status=\(crasher.terminationStatus)")
                check("\(kind): emergency handler resumed the stopped target", !stopped(vpid))
                _ = kill(vpid, SIGCONT)
                victim.terminate()
            } catch {
                check("\(kind) crash test", false, "\(error)")
            }
        }

        // -------------------------------------------------------------- P2-1/2/3
        print("\n[emergency table] single writer + concurrent readers never see a torn slot (P2-1/2/3)")
        do {
            // Values above PID_MAX (99999): a crash mid-test SIGCONTs nobody.
            // A @Sendable closure, not a local func: a local func in this
            // @MainActor method inherits main-actor isolation, and the writer
            // threads below call it off the main actor.
            let pattern: @Sendable (Int32) -> [pid_t] = { v in
                Array(repeating: v, count: Int(v % 61) + 1)
            }
            final class StopFlag: @unchecked Sendable {
                private let lock = NSLock(); private var value = false
                var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
                func set() { lock.lock(); value = true; lock.unlock() }
            }
            final class Counter: @unchecked Sendable {
                let lock = NSLock(); var torn = 0; var reads = 0
                func add(torn t: Int, reads r: Int) { lock.lock(); torn += t; reads += r; lock.unlock() }
            }
            func hammer(writers: Int, writesEach: Int) -> (torn: Int, reads: Int) {
                let counter = Counter()
                let stop = StopFlag()
                let readers = DispatchGroup()
                for _ in 0..<3 {
                    readers.enter()
                    Thread.detachNewThread {
                        var torn = 0, reads = 0
                        while !stop.isSet {
                            let snap = CapEmergency.snapshot()
                            reads += 1
                            guard let first = snap.first else { continue }
                            if snap.count != Int(first % 61) + 1 || snap.contains(where: { $0 != first }) { torn += 1 }
                        }
                        counter.add(torn: torn, reads: reads)
                        readers.leave()
                    }
                }
                let ws = DispatchGroup()
                for w in 0..<writers {
                    ws.enter()
                    Thread.detachNewThread {
                        let base = Int32(200_000 + w * 100_000)
                        for k in 1...writesEach { CapEmergency.set(pattern(base + Int32(k))) }
                        ws.leave()
                    }
                }
                ws.wait()
                stop.set()
                readers.wait()
                return (counter.torn, counter.reads)
            }
            let single = hammer(writers: 1, writesEach: 40_000)
            check("single writer: every reader snapshot is a whole publish",
                  single.torn == 0 && single.reads > 0, "torn=\(single.torn) reads=\(single.reads)")
            let multi = hammer(writers: 4, writesEach: 20_000)
            check("concurrent writers are serialized: no torn slot",
                  multi.torn == 0 && multi.reads > 0, "torn=\(multi.torn) reads=\(multi.reads)")
            CapEmergency.set([])
        }

        // ------------------------------------------------------------------ P2-4
        print("\n[stoppedByUs] crash recovery resumes only what the cap stopped (P2-4)")
        do {
            let ours = sleeper(), foreign = sleeper(), running = sleeper()
            try ours.run(); try foreign.run(); try running.run()
            Thread.sleep(forTimeInterval: 0.2)
            _ = kill(ours.processIdentifier, SIGSTOP)
            _ = kill(foreign.processIdentifier, SIGSTOP)
            Thread.sleep(forTimeInterval: 0.1)
            let record = CapRecord(key: "sbu", name: "sleep", percent: 10,
                                   targets: [target(ours), target(foreign), target(running)], at: Date(),
                                   stoppedByUs: [ours.processIdentifier, running.processIdentifier])
            let n = resumeStrandedTargets(of: record)
            check("recovery resumes the pid it stopped", !stopped(ours.processIdentifier))
            check("recovery leaves a foreign-stopped target stopped", stopped(foreign.processIdentifier))
            check("recovery signals only stopped targets", n == 1, "resumed \(n)")

            // The guardian end to end, with a pid-only legacy table out of the way.
            _ = kill(ours.processIdentifier, SIGSTOP)
            Thread.sleep(forTimeInterval: 0.1)
            let doomed = sleeper()
            try doomed.run()
            let dinfo = processBSDInfo(of: doomed.processIdentifier)
            let list = workDir.appendingPathComponent("caps-sbu.json")
            CapPersistence.url = list
            CapPersistence.write([record])
            let guardian = Process()
            guardian.executableURL = URL(fileURLWithPath: me)
            guardian.arguments = ["--cap-guardian", String(doomed.processIdentifier), CapGuardian.listFromEnv,
                                  String(dinfo.map { UInt64($0.pbi_start_tvsec) } ?? 0),
                                  String(dinfo.map { UInt64($0.pbi_start_tvusec) } ?? 0)]
            var genv = ProcessInfo.processInfo.environment
            genv[CapGuardian.listEnvKey] = list.path
            guardian.environment = genv
            guardian.standardOutput = FileHandle.nullDevice
            guardian.standardError = FileHandle.nullDevice
            try guardian.run()
            Thread.sleep(forTimeInterval: 0.5)
            doomed.terminate(); doomed.waitUntilExit()
            var waited = 0.0
            while stopped(ours.processIdentifier), waited < 8 { Thread.sleep(forTimeInterval: 0.1); waited += 0.1 }
            guardian.waitUntilExit()
            check("guardian (list path via env) resumed the pid the cap stopped", !stopped(ours.processIdentifier))
            check("guardian left the foreign-stopped target stopped", stopped(foreign.processIdentifier))

            // The live capper: a foreign-stopped target never enters the
            // emergency table or the persisted stoppedByUs.
            let hog = burner()
            try hog.run()
            Thread.sleep(forTimeInterval: 0.3)
            CapPersistence.url = workDir.appendingPathComponent("caps-live.json")
            let capper = Capper()
            capper.set(key: "sbu-live", name: "mix", percent: 5, targets: [target(hog), target(foreign)])
            var sawHogInTable = false, sawForeignInTable = false
            for _ in 0..<60 {
                let table = Set(CapEmergency.snapshot())
                if table.contains(hog.processIdentifier) { sawHogInTable = true }
                if table.contains(foreign.processIdentifier) { sawForeignInTable = true }
                Thread.sleep(forTimeInterval: 0.02)
            }
            let persisted = CapPersistence.read().first { $0.key == "sbu-live" }
            check("emergency table holds the pid the cap stopped", sawHogInTable)
            check("emergency table never holds the foreign-stopped pid", !sawForeignInTable)
            check("persisted stoppedByUs is the duty-cycled set only",
                  persisted?.stoppedByUs == [hog.processIdentifier],
                  "\(persisted?.stoppedByUs.map { "\($0)" } ?? "nil")")
            capper.clearAllSync()
            Thread.sleep(forTimeInterval: 0.2)
            check("uncap leaves the foreign-stopped target stopped", stopped(foreign.processIdentifier))
            hog.terminate()
            for p in [ours, foreign, running] { _ = kill(p.processIdentifier, SIGCONT); p.terminate() }
        } catch {
            check("stoppedByUs recovery", false, "\(error)")
        }

        // ---------------------------------------------------------------- 1.2.12
        print("\n[cap identity] kqueue exit/exec watch and hot-set duty cycling (1.2.12)")
        do {
            CapPersistence.url = workDir.appendingPathComponent("caps-kq.json")
            let capper = Capper()
            func waitEmpty(_ seconds: Double) -> Bool {
                let end = Date().addingTimeInterval(seconds)
                while Date() < end {
                    if capper.snapshot().isEmpty { return true }
                    Thread.sleep(forTimeInterval: 0.05)
                }
                return capper.snapshot().isEmpty
            }

            // Exit: a capped target killed mid-cap is dropped via NOTE_EXIT.
            let doomed = burner()
            try doomed.run()
            Thread.sleep(forTimeInterval: 0.3)
            capper.set(key: "kq-exit", name: "yes", percent: 5, targets: [target(doomed)])
            check("exit: the cap engages", everStopped(doomed.processIdentifier, over: 1.5))
            _ = kill(doomed.processIdentifier, SIGKILL)
            doomed.waitUntilExit()
            check("a capped target that exits is dropped and the cap ends (NOTE_EXIT)", waitEmpty(1.5))
            check("the exited pid left the emergency table", CapEmergency.snapshot().isEmpty,
                  "\(CapEmergency.snapshot())")

            // Exec: same pid, new image — no longer the process that was capped.
            let execer = Process()
            execer.executableURL = URL(fileURLWithPath: "/bin/sh")
            execer.arguments = ["-c", "/bin/sleep 0.7; exec /bin/sleep 5"]
            try execer.run()
            Thread.sleep(forTimeInterval: 0.15)
            let epid = execer.processIdentifier
            capper.set(key: "kq-exec", name: "sh", percent: 5, targets: [target(execer)])
            Thread.sleep(forTimeInterval: 0.2)
            check("exec: the target is admitted", capper.snapshot().first?.targets.map(\.pid) == [epid])
            check("a target that execs a new image is dropped (NOTE_EXEC) and left running",
                  waitEmpty(2.0) && !stopped(epid))
            execer.terminate()

            // Admission refuses a pid whose start time doesn't match (a reused pid).
            let live = sleeper("5")
            try live.run()
            Thread.sleep(forTimeInterval: 0.1)
            let t0 = target(live)
            let stale = CapTarget(pid: t0.pid, path: t0.path,
                                  startedAtSec: t0.startedAtSec &- 1, startedAtUsec: t0.startedAtUsec)
            capper.set(key: "kq-reuse", name: "sleep", percent: 5, targets: [stale])
            check("a pid with the wrong start time is never admitted", waitEmpty(1.0) && !stopped(live.processIdentifier))
            live.terminate()

            // Hot set: one busy pid and six idle ones — only the busy one is stopped.
            let busy = burner()
            try busy.run()
            let idlers = (0..<6).map { _ in sleeper("30") }
            for p in idlers { try p.run() }
            // Wait until Foundation.Process finishes POSIX_SPAWN_START_SUSPENDED -> SIGCONT
            // handoff on every child, even on a saturated host.
            let spawnSettledBy = Date().addingTimeInterval(2.0)
            while Date() < spawnSettledBy {
                if !stopped(busy.processIdentifier) && !idlers.contains(where: { stopped($0.processIdentifier) }) {
                    break
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
            Thread.sleep(forTimeInterval: 0.25)
            // 1 %: the busy pid exceeds it even on a machine so loaded that `yes`
            // only gets a few percent, so the test is about selection, not load.
            capper.set(key: "kq-hot", name: "mix", percent: 1,
                       targets: [target(busy)] + idlers.map { target($0) })
            var busyStopped = false, idleStopped = false
            let end = Date().addingTimeInterval(2.5)
            while Date() < end {
                if stopped(busy.processIdentifier) { busyStopped = true }
                if idlers.contains(where: { stopped($0.processIdentifier) }) { idleStopped = true }
                Thread.sleep(forTimeInterval: 0.004)
            }
            let rec = CapPersistence.read().first { $0.key == "kq-hot" }
            check("hot set: the busy pid is duty-cycled", busyStopped)
            check("hot set: idle pids in the group are never stopped", !idleStopped)
            check("hot set: persisted stoppedByUs is the busy pid only",
                  rec?.stoppedByUs == [busy.processIdentifier], "\(rec?.stoppedByUs ?? [])")
            capper.clearAllSync()
            Thread.sleep(forTimeInterval: 0.1)
            check("hot set: nothing left stopped after uncap",
                  !stopped(busy.processIdentifier) && !idlers.contains { stopped($0.processIdentifier) })
            busy.terminate()
            for p in idlers { p.terminate() }
            CapPersistence.url = savedCapsURL
        } catch {
            check("cap identity", false, "\(error)")
        }

        // ------------------------------------------------------------------ P2-9
        print("\n[record before stop] no SIGSTOP without a recovery record on disk (P2-9)")
        do {
            let hog = burner()
            try hog.run()
            Thread.sleep(forTimeInterval: 0.3)
            CapPersistence.url = URL(fileURLWithPath: "/dev/null/processx-selftest-caps.json")
            check("the unwritable record really fails", !CapPersistence.write([]))
            let capper = Capper()
            capper.set(key: "nodisk", name: "yes", percent: 5, targets: [target(hog)])
            check("cap with no recovery record never suspends", !everStopped(hog.processIdentifier, over: 1.0))
            check("cap with no recovery record is refused", capper.snapshot().isEmpty)
            capper.clearAllSync()
            hog.terminate()
        } catch {
            check("persist-before-stop", false, "\(error)")
        }

        // ----------------------------------------------------------------- P2-10
        print("\n[guardian backoff] a guardian that can't start is retried with backoff (P2-10)")
        do {
            check("backoff doubles from 0.5 s and caps at 60 s",
                  Capper.guardianBackoff(afterFailures: 0) == 0 && Capper.guardianBackoff(afterFailures: 1) == 0.5
                  && Capper.guardianBackoff(afterFailures: 3) == 2 && Capper.guardianBackoff(afterFailures: 20) == 60)
            let hog = burner()
            try hog.run()
            Thread.sleep(forTimeInterval: 0.3)
            CapPersistence.url = workDir.appendingPathComponent("caps-backoff.json")
            Capper.guardianExecutableOverride = workDir.appendingPathComponent("no-such-capguard").path
            let capper = Capper()
            capper.set(key: "backoff", name: "yes", percent: 50, targets: [target(hog)])
            Thread.sleep(forTimeInterval: 1.6)
            let attempts = capper.guardianSpawnAttempts
            // Without backoff: one attempt per 200 ms period, ~8 here.
            check("failed guardian spawns are backed off, not retried every period",
                  attempts >= 1 && attempts <= 3, "attempts=\(attempts) in 1.6 s")
            capper.clearAllSync()
            Capper.guardianExecutableOverride = nil
            hog.terminate()
        } catch {
            check("guardian backoff", false, "\(error)")
        }

        // ------------------------------------------------------------------ P2-6
        print("\n[cleanup bytes] measured reclaim is never replaced by the estimate (P2-6)")
        do {
            let gb: UInt64 = 1 << 30
            let none = DiskCleanupEngine.summarize(beforeFreeBytes: 100 * gb, afterFreeBytes: 100 * gb,
                                                   estimatedUnlinkedBytes: 4 << 20, deletedFiles: 3, errors: [])
            check("hard-linked / snapshot-pinned unlink reports 0 reclaimed, not the estimate",
                  none.measuredReclaimedBytes == 0 && none.estimatedUnlinkedBytes == 4 << 20)
            let some = DiskCleanupEngine.summarize(beforeFreeBytes: 100 * gb, afterFreeBytes: 100 * gb + 50,
                                                   estimatedUnlinkedBytes: 4 << 20, deletedFiles: 3, errors: [])
            check("reclaimed is the measured free-space delta", some.measuredReclaimedBytes == 50)
            let shrank = DiskCleanupEngine.summarize(beforeFreeBytes: 100 * gb, afterFreeBytes: 100 * gb - 10,
                                                     estimatedUnlinkedBytes: 0, deletedFiles: 0, errors: [])
            check("a shrinking volume reads as a negative delta, floored at 0 reclaimed",
                  shrank.measuredFreeDeltaBytes == -10 && shrank.measuredReclaimedBytes == 0)
        }

        // ------------------------------------------------------------------ P2-7
        print("\n[asys side effect] uncapping a ProcessX cap leaves asys alone (P2-7)")
        MainActor.assumeIsolated {
            let asysDir = workDir.appendingPathComponent("asys", isDirectory: true)
            try? FileManager.default.createDirectory(at: asysDir, withIntermediateDirectories: true)
            AsysBridge.stateDirOverride = asysDir
            CapPersistence.url = workDir.appendingPathComponent("caps-asys.json")
            let m = Monitor()
            m.clearCap(key: "a:SomeApp", name: "SomeApp")
            m.clearAllCaps()
            let control = asysDir.appendingPathComponent("cap-control.json")
            check("no asys hold-off written when asys never capped the app",
                  !FileManager.default.fileExists(atPath: control.path))
            AsysBridge.stateDirOverride = nil
        }

        // ----------------------------------------------------------------- P2-12
        print("\n[asys dev-scan] large stdout/stderr never deadlocks the scan (P2-12)")
        do {
            let script = """
            head -c 120000 /dev/zero | tr '\\0' e >&2
            /usr/bin/awk 'BEGIN{printf "{\\"findings\\":["; for(i=0;i<3000;i++) printf "{\\"path\\":\\"/tmp/px-%06d\\",\\"bytes\\":%d},", i, i; printf "{\\"path\\":\\"/tmp/end\\"}],\\"elapsed_secs\\":1}"}'
            """
            let started = Date()
            let out = SystemIntegrations.runDevScanSync(executable: "/bin/sh", arguments: ["-c", script],
                                                        timeoutSeconds: 6)
            let secs = Date().timeIntervalSince(started)
            check("~200 KB of output parses instead of timing out",
                  out.errorMessage == nil && out.findings.count == 3001,
                  "findings=\(out.findings.count) err=\(out.errorMessage ?? "nil") in \(String(format: "%.1f", secs))s")
        }

        // -------------------------------------------------------------------- M2
        print("\n[asys pipe cap] overrun is killed, closed, and not parsed (M2)")
        do {
            let started = Date()
            let flood = SystemIntegrations.runDevScanSync(
                executable: "/bin/sh", arguments: ["-c", "head -c 9000000 /dev/zero"], timeoutSeconds: 8)
            let secs = Date().timeIntervalSince(started)
            check("output over 8 MiB is refused and not parsed",
                  flood.findings.isEmpty && flood.errorMessage?.contains("8 MiB") == true && secs < 5,
                  "err=\(flood.errorMessage ?? "nil") in \(String(format: "%.2f", secs))s")

            let pidfile = workDir.appendingPathComponent("m2-ignore-term.pid")
            let script = """
            trap '' TERM
            echo $$ > '\(pidfile.path)'
            while :; do :; done
            """
            let t0 = Date()
            let timed = SystemIntegrations.runDevScanSync(
                executable: "/bin/sh", arguments: ["-c", script], timeoutSeconds: 0.6)
            let elapsed = Date().timeIntervalSince(t0)
            let pidText = (try? String(contentsOf: pidfile, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let pid = pid_t(pidText) ?? -1
            let alive = pid > 0 && kill(pid, 0) == 0
            check("a scan that ignores SIGTERM is SIGKILL'd and the readers return",
                  timed.findings.isEmpty && timed.errorMessage?.contains("timed out") == true
                  && !alive && elapsed < 3,
                  "err=\(timed.errorMessage ?? "nil") alive=\(alive) pid=\(pid) in \(String(format: "%.2f", elapsed))s")
            if alive { _ = kill(pid, SIGKILL) }
        }

        // -------------------------------------------------------------------- M4
        print("\n[caps.json owners] a live neighbour is not resumed or clobbered (M4)")
        do {
            let owner = sleeper("30"), victim = sleeper("30"), bareVictim = sleeper("30")
            try owner.run(); try victim.run(); try bareVictim.run()
            Thread.sleep(forTimeInterval: 0.2)
            defer {
                for p in [owner, victim, bareVictim] {
                    _ = kill(p.processIdentifier, SIGCONT)
                    p.terminate()
                }
                CapPersistence.url = savedCapsURL
            }
            let opid = owner.processIdentifier
            let oinfo = processBSDInfo(of: opid)
            let vpid = victim.processIdentifier
            let vinfo = processBSDInfo(of: vpid)
            let bpid = bareVictim.processIdentifier
            let binfo = processBSDInfo(of: bpid)
            _ = kill(vpid, SIGSTOP)
            _ = kill(bpid, SIGSTOP)
            Thread.sleep(forTimeInterval: 0.1)
            let file = workDir.appendingPathComponent("caps-m4.json")
            CapPersistence.url = file
            func tgt(_ pid: pid_t, _ info: proc_bsdinfo?) -> CapTarget {
                CapTarget(pid: pid, path: executablePath(of: pid) ?? "/bin/sleep",
                          startedAtSec: info.map { UInt64($0.pbi_start_tvsec) } ?? 0,
                          startedAtUsec: info.map { UInt64($0.pbi_start_tvusec) } ?? 0)
            }
            let foreign = CapRecord(
                key: "m4-foreign", name: "sleep", percent: 10, targets: [tgt(vpid, vinfo)], at: Date(),
                ownerPid: opid,
                ownerStartSec: oinfo.map { UInt64($0.pbi_start_tvsec) },
                ownerStartUsec: oinfo.map { UInt64($0.pbi_start_tvusec) },
                stoppedByUs: [vpid])
            check("foreign record reaches disk", CapPersistence.write([foreign]))
            check("owner with a matching start time counts as live", CapPersistence.ownerIsLive(foreign))
            Capper.releaseOrphans()
            check("live owner's target stays stopped", stopped(vpid))
            check("live owner's record stays in caps.json",
                  CapPersistence.read().contains { $0.key == "m4-foreign" })
            let meInfo = processBSDInfo(of: getpid())
            let ours = CapRecord(
                key: "m4-ours", name: "ours", percent: 10, targets: [], at: Date(),
                ownerPid: getpid(),
                ownerStartSec: meInfo.map { UInt64($0.pbi_start_tvsec) },
                ownerStartUsec: meInfo.map { UInt64($0.pbi_start_tvusec) })
            check("our write keeps the other owner's record", CapPersistence.write([ours]))
            let merged = CapPersistence.read()
            check("merge has both owners",
                  merged.contains { $0.key == "m4-foreign" } && merged.contains { $0.key == "m4-ours" },
                  "keys=\(merged.map(\.key))")
            check("write([]) drops only our records", CapPersistence.write([]))
            let afterEmpty = CapPersistence.read()
            check("neighbour remains and ours is gone",
                  afterEmpty.contains { $0.key == "m4-foreign" } && !afterEmpty.contains { $0.key == "m4-ours" },
                  "keys=\(afterEmpty.map(\.key))")
            let lockPath = file.deletingPathExtension().appendingPathExtension("lock").path
            check("caps lock file is mode 0600", SecureIO.mode(of: lockPath) == 0o600,
                  String(SecureIO.mode(of: lockPath) ?? 0, radix: 8))

            let bare = CapRecord(
                key: "m4-bare", name: "bare", percent: 10, targets: [tgt(bpid, binfo)], at: Date(),
                ownerPid: opid, ownerStartSec: nil, ownerStartUsec: nil, stoppedByUs: [bpid])
            check("a pid with no start time is not a live owner", !CapPersistence.ownerIsLive(bare))
            check("bare-pid record is stored beside the live one", CapPersistence.write([bare]))
            Capper.releaseOrphans()
            check("bare-pid owner's target is resumed", !stopped(bpid))
            check("live owner is still protected after that release",
                  stopped(vpid) && CapPersistence.read().contains { $0.key == "m4-foreign" }
                  && !CapPersistence.read().contains { $0.key == "m4-bare" })

            owner.terminate()
            owner.waitUntilExit()
            Capper.releaseOrphans()
            check("dead owner's target is resumed", !stopped(vpid))
            check("dead owner's record is dropped",
                  !CapPersistence.read().contains { $0.key == "m4-foreign" })
        } catch {
            check("caps.json owner merge", false, "\(error)")
        }

        // ----------------------------------------------------------- v1.2.14 QA
        print("\n[v1.2.14 audit] intermediate-symlink scan/execute containment, active-cap update, capper identity & pipe sync")
        do {
            // 1. P0 DiskCleanupEngine: intermediate symlinks under home must fail closed
            // across targetPaths(), measureDirectory(), scan(), execute(), and direct non-cache paths.
            let auditHome = workDir.appendingPathComponent("audit-home", isDirectory: true)
            let realCachesPnpm = auditHome.appendingPathComponent("Library/Caches.real/pnpm", isDirectory: true)
            let realKeep = realCachesPnpm.appendingPathComponent("keep.txt")
            let workspaceUv = auditHome.appendingPathComponent("workspace/uv", isDirectory: true)
            let workspaceSrc = workspaceUv.appendingPathComponent("main.rs")
            try FileManager.default.createDirectory(at: realCachesPnpm, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: workspaceUv, withIntermediateDirectories: true)
            try Data("precious-cache-target".utf8).write(to: realKeep)
            try Data("fn main() {}".utf8).write(to: workspaceSrc)
            try FileManager.default.createSymbolicLink(
                at: auditHome.appendingPathComponent("Library/Caches"),
                withDestinationURL: auditHome.appendingPathComponent("Library/Caches.real")
            )
            try FileManager.default.createSymbolicLink(
                at: auditHome.appendingPathComponent(".cache"),
                withDestinationURL: auditHome.appendingPathComponent("workspace")
            )

            let idle = DiskCleanupEngine.detectActiveBuilds(runningProcessNames: [])
            let nodeTargets = DiskCleanupEngine.targetPaths(for: .nodeJsCaches, home: auditHome.path, activeBuilds: idle)
            check("targetPaths rejects intermediate symlink Library/Caches -> Caches.real",
                  !nodeTargets.contains { $0.resolvedPath.contains("Caches.real") || $0.displayPath.contains("pnpm") },
                  "targets=\(nodeTargets.map(\.resolvedPath))")
            let brewTargets = DiskCleanupEngine.targetPaths(for: .homebrewDevCaches, home: auditHome.path, activeBuilds: idle)
            check("targetPaths rejects intermediate symlink .cache -> workspace",
                  !brewTargets.contains { $0.resolvedPath.contains("workspace") || $0.displayPath.contains("uv") },
                  "targets=\(brewTargets.map(\.resolvedPath))")

            let measuredViaMidLink = DiskCleanupEngine.measureDirectory(
                atPath: auditHome.appendingPathComponent("Library/Caches/pnpm").path,
                home: auditHome.path
            )
            check("measureDirectory refuses intermediate symlink path",
                  measuredViaMidLink.bytes == 0 && measuredViaMidLink.files == 0,
                  "bytes=\(measuredViaMidLink.bytes) files=\(measuredViaMidLink.files)")

            final class CleanupBox: @unchecked Sendable {
                var scan: DiskCleanupEngine.ScanResult?
                var exec: DiskCleanupEngine.ExecutionResult?
            }
            let cbox = CleanupBox()
            let csem = DispatchSemaphore(value: 0)
            let homePath = auditHome.path
            Task.detached {
                let sc = await DiskCleanupEngine.scan(home: homePath)
                let allEnabled = sc.items.map { item -> DiskCleanupEngine.ScanItem in
                    var copy = item
                    if copy.category != .dockerPrune { copy.isEnabled = true }
                    return copy
                }
                let ex = await DiskCleanupEngine.execute(items: allEnabled, home: homePath, beforeFreeBytes: 0)
                cbox.scan = sc
                cbox.exec = ex
                csem.signal()
            }
            csem.wait()
            check("scan() reports 0 reclaimable bytes across intermediate-symlinked caches",
                  (cbox.scan?.totalReclaimableBytes ?? 999) == 0,
                  "reclaimable=\(cbox.scan?.totalReclaimableBytes ?? 999)")
            check("execute() deletes 0 files across intermediate-symlinked caches",
                  (cbox.exec?.deletedFiles ?? 999) == 0
                  && FileManager.default.fileExists(atPath: realKeep.path)
                  && FileManager.default.fileExists(atPath: workspaceSrc.path),
                  "deleted=\(cbox.exec?.deletedFiles ?? -1) keep=\(FileManager.default.fileExists(atPath: realKeep.path)) main.rs=\(FileManager.default.fileExists(atPath: workspaceSrc.path))")

            let directNonCache = DiskCleanupEngine.removeContentsSafely(atPath: workspaceUv.path, home: auditHome.path)
            check("removeContentsSafely refuses arbitrary non-cache directory ~/workspace/uv",
                  directNonCache.files == 0
                  && !directNonCache.errors.isEmpty
                  && FileManager.default.fileExists(atPath: workspaceSrc.path),
                  "files=\(directNonCache.files) errors=\(directNonCache.errors)")
        } catch {
            check("disk cleanup intermediate-symlink containment", false, "\(error)")
        }

        // 2. P1 Monitor.setCap / capRefusal while active cap is in SSTOP (single & mixed hot/idle)
        MainActor.assumeIsolated {
            let savedCaps = CapPersistence.url
            CapPersistence.url = workDir.appendingPathComponent("caps-update-sstop.json")
            let fifo = workDir.appendingPathComponent("audit-idle-fifo").path
            _ = mkfifo(fifo, 0o600)

            let spawn = Process()
            spawn.executableURL = URL(fileURLWithPath: "/bin/sh")
            spawn.arguments = [
                "-c",
                "/usr/bin/yes >/dev/null 2>&1 & echo $!; /bin/dd if=/dev/zero of=/dev/null bs=65536 </dev/null >/dev/null 2>&1 & echo $!; /bin/dd if='\(fifo)' of=/dev/null </dev/null >/dev/null 2>&1 & echo $!"
            ]
            let pipe = Pipe()
            spawn.standardOutput = pipe
            var spawned: [pid_t] = []
            defer {
                for p in spawned { _ = kill(p, SIGCONT); _ = kill(p, SIGKILL) }
                CapPersistence.url = savedCaps
            }
            do {
                try spawn.run()
                let out = pipe.fileHandleForReading.readDataToEndOfFile()
                spawn.waitUntilExit()
                spawned = String(decoding: out, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { pid_t($0) }
                guard spawned.count == 3 else {
                    check("spawned detached single + mixed burners", false, "got \(spawned.count)"); return
                }
                let yesPid = spawned[0], hotDdPid = spawned[1], idleDdPid = spawned[2]

                let m = Monitor()
                m.setWindowVisible(false)
                Thread.sleep(forTimeInterval: 0.5)
                m.tick()

                // 2a: Single-process group (`d:yes`) capped at 5%, sampled during SSTOP, then updated to 25%.
                if let yesKey = m.model.byPID[yesPid]?.groupKey, let yesGroup = m.model.group(for: yesKey) {
                    m.setCap(yesGroup, percent: 5)
                    var sampledStopped = false
                    for _ in 0..<40 {
                        if stopped(yesPid) {
                            m.tick()
                            if m.model.byPID[yesPid]?.isStopped == true { sampledStopped = true; break }
                        }
                        Thread.sleep(forTimeInterval: 0.03)
                    }
                    check("sampled single capped target during its SSTOP phase", sampledStopped)
                    if let liveYesGroup = m.model.group(for: yesKey) {
                        check("capRefusal stays nil for our own SSTOP'd cap",
                              m.capRefusal(liveYesGroup) == nil,
                              m.capRefusal(liveYesGroup) ?? "nil")
                        m.setCap(liveYesGroup, percent: 25)
                        check("setCap updates cap percent while target is SSTOP'd by us",
                              m.cap(forKey: yesKey)?.percent == 25,
                              "percent=\(m.cap(forKey: yesKey)?.percent ?? -1) msg=\(m.lastMessage ?? "")")
                    }
                    m.clearCap(key: yesKey, name: yesGroup.name)
                } else {
                    check("single burner group present", false)
                }

                // 2b: Mixed group (`d:dd`: 1 hot spinning + 1 idle FIFO-blocked) updated while hot is in SSTOP.
                if let ddKey = m.model.byPID[hotDdPid]?.groupKey, let ddGroup = m.model.group(for: ddKey) {
                    m.setCap(ddGroup, percent: 5)
                    Thread.sleep(forTimeInterval: 1.3) // let hot-set converge so only hotDdPid stops
                    var sampledMixedStop = false
                    for _ in 0..<40 {
                        if stopped(hotDdPid) && !stopped(idleDdPid) {
                            m.tick()
                            if m.model.byPID[hotDdPid]?.isStopped == true
                                && m.model.byPID[idleDdPid]?.isStopped == false {
                                sampledMixedStop = true
                                break
                            }
                        }
                        Thread.sleep(forTimeInterval: 0.03)
                    }
                    check("sampled mixed group with hot pid in SSTOP and idle pid running", sampledMixedStop)
                    if let liveDdGroup = m.model.group(for: ddKey) {
                        m.setCap(liveDdGroup, percent: 25)
                        let keptPids = Set(m.cap(forKey: ddKey)?.targets.map(\.pid) ?? [])
                        check("setCap percentage update retains hot SSTOP'd pid in mixed group",
                              keptPids.contains(hotDdPid) && keptPids.contains(idleDdPid),
                              "targets=\(keptPids) expected hot=\(hotDdPid), idle=\(idleDdPid)")
                    }
                    m.clearCap(key: ddKey, name: ddGroup.name)
                } else {
                    check("mixed dd group present", false)
                }
                Thread.sleep(forTimeInterval: 0.3)
            } catch {
                check("active-cap update test", false, "\(error)")
            }
        }

        // 3. P1 Capper: populate kernel start time when omitted, reject mismatched retarget on existing pid,
        // and scope reconcileWithDisk() to our own owner identity.
        do {
            let savedCaps = CapPersistence.url
            let file = workDir.appendingPathComponent("caps-identity-audit.json")
            CapPersistence.url = file
            let s = sleeper("30"), otherOwner = sleeper("30")
            try s.run(); try otherOwner.run()
            Thread.sleep(forTimeInterval: 0.15)
            defer {
                _ = kill(s.processIdentifier, SIGCONT); s.terminate()
                otherOwner.terminate()
                CapPersistence.url = savedCaps
            }
            let spid = s.processIdentifier
            let spath = executablePath(of: spid) ?? "/bin/sleep"
            let capper = Capper()
            capper.set(key: "audit-ident", name: "sleep", percent: 50,
                       targets: [CapTarget(pid: spid, path: spath)]) // startedAtSec omitted (0)
            let snap1 = capper.snapshot().first { $0.key == "audit-ident" }
            check("admit populates kernel startedAtSec into persisted CapTarget when omitted",
                  (snap1?.targets.first?.startedAtSec ?? 0) > 0,
                  "startedAtSec=\(snap1?.targets.first?.startedAtSec ?? 0)")

            // Retargeting existing pid with a wrong binary/start-time must NOT overwrite admitted target with unverified path.
            capper.set(key: "audit-ident", name: "sleep", percent: 40,
                       targets: [CapTarget(pid: spid, path: "/sbin/launchd", startedAtSec: 999, startedAtUsec: 0)])
            let snap2 = capper.snapshot().first { $0.key == "audit-ident" }
            check("retarget refuses mismatched identity on an already-watched pid",
                  snap2?.targets.contains(where: { $0.path == "/sbin/launchd" }) != true,
                  "targets=\(snap2?.targets ?? [])")

            // Re-establish valid cap, then replace caps.json with ONLY another live owner's record for the same key.
            capper.set(key: "audit-ident", name: "sleep", percent: 40, targets: [target(s)])
            check("valid cap re-established", !capper.snapshot().isEmpty)
            let oinfo = processBSDInfo(of: otherOwner.processIdentifier)
            let neighbourOnly = [CapRecord(
                key: "audit-ident", name: "sleep", percent: 40, targets: [], at: Date(),
                ownerPid: otherOwner.processIdentifier,
                ownerStartSec: oinfo.map { UInt64($0.pbi_start_tvsec) },
                ownerStartUsec: oinfo.map { UInt64($0.pbi_start_tvusec) }
            )]
            let rawNeighbour = try JSONEncoder().encode(neighbourOnly)
            _ = SecureIO.writeAtomically(rawNeighbour, to: file, mode: 0o600)
            capper.reconcileWithDisk()
            check("reconcileWithDisk drops our cap when only another owner has that key on disk",
                  capper.snapshot().isEmpty,
                  "remaining=\(capper.snapshot().map(\.key))")
            capper.clearAllSync()
        } catch {
            check("capper identity & owner-scoped disk reconcile", false, "\(error)")
        }

        // 4. P1 SystemIntegrations.runDevScanSync: lingering background child holding pipe open respects timeout
        // without stalling 5s+ or crashing on concurrent NSFileHandle close.
        do {
            let pidFile = workDir.appendingPathComponent("lingering-grandchild.pid")
            let script = """
            /bin/sleep 30 &
            echo $! > '\(pidFile.path)'
            exit 0
            """
            let t0 = Date()
            let res = SystemIntegrations.runDevScanSync(executable: "/bin/sh", arguments: ["-c", script], timeoutSeconds: 0.5)
            let elapsed = Date().timeIntervalSince(t0)
            if let txt = try? String(contentsOf: pidFile, encoding: .utf8),
               let gpid = pid_t(txt.trimmingCharacters(in: .whitespacesAndNewlines)), gpid > 0 {
                _ = kill(gpid, SIGKILL)
            }
            check("lingering pipe-holding grandchild respects scan timeout budget (< 2.0s) without crash",
                  res.findings.isEmpty && res.errorMessage != nil && elapsed < 2.0,
                  "elapsed=\(String(format: "%.2f", elapsed))s err=\(res.errorMessage ?? "nil")")
        }
    }
}
