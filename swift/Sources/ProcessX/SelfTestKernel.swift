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
                  g.map { Policy.capGroupRefusal($0)?.contains("Slow Down") == true } == true,
                  g.flatMap { Policy.capGroupRefusal($0) } ?? "allowed")
            check("the job's children share the refused group",
                  m.byPID[9104]?.groupKey == m.byPID[9103]?.groupKey)

            let direct = [s(9200, 1, terminal), s(9201, 9200, "/opt/homebrew/bin/node")]
            let m2 = Grouping.build(procs: direct, frontPID: nil, myUID: uid)
            let g2 = m2.byPID[9201].flatMap { m2.group(for: $0.groupKey) }
            check("a session the terminal runs directly (no shell) stays cappable",
                  g2?.kind == .cli && g2?.jobControlShell == nil && g2.map { Policy.capGroupRefusal($0) == nil } == true)
            let app = [s(9300, 1, "/Applications/Slack.app/Contents/MacOS/Slack")]
            let m3 = Grouping.build(procs: app, frontPID: nil, myUID: uid)
            check("an ordinary app group is unaffected",
                  m3.groups.first.map { Policy.capGroupRefusal($0) == nil } == true)
        }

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
    }
}
