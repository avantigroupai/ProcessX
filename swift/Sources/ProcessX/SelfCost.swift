import Darwin
import Foundation
import SwiftUI

/// `ProcessX --selfcost [seconds] [--report-only] [--only <scenario>]`
///
/// The self-CPU policy, as a test: ProcessX must never use more than **2 % of
/// one core** itself; the targets are **< 0.5 %** with nothing on screen and
/// **< 1.5 %** while holding a hard cap on a 90-process group.
///
/// Each scenario runs in a **fresh child process** of this same binary
/// (`--selfcost-child <scenario> <seconds>`). The child builds the real
/// `Monitor` (real timer, real sampler, real `Capper`), lets it warm up, and
/// then reads its own `proc_pid_rusage(RUSAGE_INFO_V6)` and `PROC_PIDTASKINFO`
/// across the measurement window. A fresh process matters: the task syscall
/// counters are 32-bit and a ProcessX that has been up for days has them
/// pinned at 2^31−1.
///
/// The hard gates are **counts** — syscalls, Mach traps, wakeups — normalised
/// by the number of processes on the machine. Those mean the same thing on a
/// P-core and an E-core. CPU % is gated only against the policy numbers, and
/// a CPU-% miss is re-run (median of three) before it is called a failure,
/// because a busy Mac bills identical work very differently depending on
/// which cores it lands on.
///
/// The cap scenarios use **real load**: 90 `dd` processes, detached to launchd
/// so they form one background group the way an app's helpers do — a few
/// spinning on `/dev/zero`, the rest blocked opening a FIFO nobody writes.
/// The cap genuinely suspends them, and the harness checks the cap still holds
/// its target, so a speed-up that quietly stops enforcing fails here.
enum SelfCost {

    // MARK: scenarios & budgets

    struct Scenario {
        let name: String
        let summary: String
        let hot: Int            // cap scenarios: spinning burners
        let idle: Int           // cap scenarios: blocked burners
        let capPercent: Double  // 0 = no cap
        /// Absolute ceiling for this scenario (% of one core).
        let cpuBudget: Double
        /// Unix syscalls per second allowed per process on the machine, plus a constant.
        let unixPerProc: Double
        let unixConst: Double
        let machPerSec: Double
        let wakeupsPerSec: Double
        /// false = measured and printed, never counted as a failure.
        var gated = true
        /// true = run only when named with `--only`.
        var onDemand = false
    }

    /// The policy ceiling. Nothing ProcessX does may exceed this.
    static let policyCeiling = 2.0

    static let scenarios: [Scenario] = [
        Scenario(name: "idle", summary: "menu bar only — window hidden, popover closed, no caps",
                 hot: 0, idle: 0, capPercent: 0, cpuBudget: 0.5,
                 unixPerProc: 0.6, unixConst: 25, machPerSec: 60, wakeupsPerSec: 2.0),
        Scenario(name: "popover", summary: "the menu open — MenuContent hosted in a real on-screen window, as the popover is",
                 hot: 0, idle: 0, capPercent: 0, cpuBudget: policyCeiling,
                 unixPerProc: 0.6, unixConst: 60, machPerSec: 1_500, wakeupsPerSec: 4.0),
        // Not something the app does: ImageRenderer re-lays-out and CPU-rasterises
        // the whole popover on every publish, where the live popover diffs and
        // composites on the GPU. Kept as a pessimistic bound on view cost; reported,
        // never gated.
        Scenario(name: "popover-raster", summary: "info only — full ImageRenderer CPU raster of MenuContent per publish (pessimistic bound)",
                 hot: 0, idle: 0, capPercent: 0, cpuBudget: policyCeiling,
                 unixPerProc: 0.6, unixConst: 60, machPerSec: 1_500, wakeupsPerSec: 4.0, gated: false),
        // Diagnostic: everything an open menu makes the model do (2 s full walk,
        // per-process GPU, memory and disk for the tiles, publishing), with no view
        // attached. `popover` minus this is what the SwiftUI menu itself costs.
        Scenario(name: "popover-model", summary: "info only — the menu-open model work with no view attached",
                 hot: 0, idle: 0, capPercent: 0, cpuBudget: policyCeiling,
                 unixPerProc: 0.6, unixConst: 60, machPerSec: 1_500, wakeupsPerSec: 4.0, gated: false, onDemand: true),
        Scenario(name: "cap90", summary: "hard cap 25% on a 90-process group (6 spinning, 84 idle), UI hidden",
                 hot: 6, idle: 84, capPercent: 25, cpuBudget: 1.5,
                 unixPerProc: 0.6, unixConst: 700, machPerSec: 200, wakeupsPerSec: 14.0),
        Scenario(name: "cap90-idle", summary: "hard cap 25% on a 90-process group that never reaches it",
                 hot: 0, idle: 90, capPercent: 25, cpuBudget: 0.5,
                 unixPerProc: 0.6, unixConst: 150, machPerSec: 80, wakeupsPerSec: 3.0),
    ]

    /// Allowed error, in points of one core, between the cap and what the
    /// capped group actually got over the window.
    static let capTolerance = 6.0

    // MARK: measurement

    struct Usage {
        var wall: Double
        var cpuNs: Double
        var instructions: UInt64
        var cycles: UInt64
        var wakeups: UInt64
        var footprint: UInt64
        var unix: Int64
        var mach: Int64
        var csw: Int64
        var faults: Int64

        static let ticksToNs: Double = {
            var tb = mach_timebase_info_data_t()
            mach_timebase_info(&tb)
            return Double(tb.numer) / Double(tb.denom)
        }()

        static func now(_ pid: pid_t = getpid()) -> Usage {
            var r = rusage_info_v6()
            _ = withUnsafeMutablePointer(to: &r) { p in
                p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V6, $0)
                }
            }
            var t = proc_taskinfo()
            _ = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &t, Int32(MemoryLayout<proc_taskinfo>.size))
            return Usage(
                wall: CFAbsoluteTimeGetCurrent(),
                cpuNs: Double(r.ri_user_time &+ r.ri_system_time) * ticksToNs,
                instructions: r.ri_instructions, cycles: r.ri_cycles,
                wakeups: r.ri_interrupt_wkups &+ r.ri_pkg_idle_wkups,
                footprint: r.ri_phys_footprint,
                unix: Int64(t.pti_syscalls_unix), mach: Int64(t.pti_syscalls_mach),
                csw: Int64(t.pti_csw), faults: Int64(t.pti_faults))
        }
    }

    struct Result: Codable {
        var scenario: String
        var seconds: Double
        var nproc: Double
        var cpuPct: Double
        var unixPerSec: Double
        var machPerSec: Double
        var wakeupsPerSec: Double
        var cswPerSec: Double
        var faultsPerSec: Double
        var instructionsPerSec: Double
        var footprintMB: Double
        var capTarget: Double = 0
        var capAchieved: Double = 0
        var capHeld: Bool = true
        var capStoppedSomething: Bool = true
        var leftStopped: Int = 0
        var error: String = ""
    }

    static func processCount() -> Int {
        let n = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        return max(0, Int(n) / MemoryLayout<pid_t>.size)
    }

    // MARK: parent

    @MainActor
    static func runParent(_ args: [String]) -> Never {
        let seconds = args.firstIndex(of: "--selfcost").flatMap { i -> Double? in
            i + 1 < args.count ? Double(args[i + 1]) : nil
        } ?? 40
        let reportOnly = args.contains("--report-only")
        let only = args.firstIndex(of: "--only").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        let exe = Bundle.main.executableURL?.path ?? executablePath(of: getpid()) ?? CommandLine.arguments[0]

        print("ProcessX self-cost (\(String(format: "%.0f", seconds)) s per scenario, \(processCount()) processes, "
              + "\(SystemStats.coreCount) cores)\n")
        print("policy: ProcessX ≤ \(policyCeiling)% of one core always; idle < 0.5%; active cap < 1.5%\n")

        var failures: [String] = []
        var results: [Result] = []
        for s in scenarios where (only == nil && !s.onDemand) || only == s.name {
            print("[\(s.name)] \(s.summary)")
            var runs: [Result] = []
            var r = runChildProcess(exe: exe, scenario: s.name, seconds: seconds)
            runs.append(r)
            // CPU % is the one noisy number. A miss is re-run up to twice and
            // judged on the median; the count gates are judged on the first run.
            if r.error.isEmpty, r.cpuPct > s.cpuBudget, !reportOnly, s.gated {
                print("  cpu \(fmt(r.cpuPct))% over \(fmt(s.cpuBudget))% — re-running for a median of three")
                for _ in 0..<2 { runs.append(runChildProcess(exe: exe, scenario: s.name, seconds: seconds)) }
                let sorted = runs.map(\.cpuPct).sorted()
                r.cpuPct = sorted[sorted.count / 2]
            }
            results.append(r)
            let missed = report(s, r, runs: runs)
            if s.gated { failures += missed } else if !missed.isEmpty {
                print("  (info-only scenario: \(missed.count) over-budget line(s) not counted)")
            }
            print("")
        }

        print("JSON " + (String(data: (try? JSONEncoder().encode(results)) ?? Data(), encoding: .utf8) ?? "[]"))
        if failures.isEmpty {
            print("\nSELFCOST PASS — \(results.count) scenario(s) within budget")
            exit(0)
        }
        print("\nSELFCOST \(reportOnly ? "REPORT (gates not enforced)" : "FAIL") — \(failures.count) gate(s) over budget:")
        for f in failures { print("  - \(f)") }
        exit(reportOnly ? 0 : 1)
    }

    private static func fmt(_ v: Double, _ digits: Int = 2) -> String { String(format: "%.\(digits)f", v) }

    /// Print one scenario's numbers and return the gates it missed.
    private static func report(_ s: Scenario, _ r: Result, runs: [Result]) -> [String] {
        if !r.error.isEmpty {
            print("  ERROR: \(r.error)")
            return ["\(s.name): \(r.error)"]
        }
        var fails: [String] = []
        func gate(_ label: String, _ value: Double, _ limit: Double, _ unit: String, digits: Int = 2) {
            let ok = value <= limit
            print("  \(ok ? "ok  " : "FAIL") \(label.padding(toLength: 26, withPad: " ", startingAt: 0)) "
                  + "\(fmt(value, digits))\(unit)  (budget ≤ \(fmt(limit, digits))\(unit))")
            if !ok { fails.append("\(s.name): \(label) \(fmt(value, digits))\(unit) > \(fmt(limit, digits))\(unit)") }
        }
        let cpuNote = runs.count > 1 ? " [median of \(runs.map { fmt($0.cpuPct) }.joined(separator: ", "))]" : ""
        gate("self CPU (% of one core)", r.cpuPct, min(s.cpuBudget, policyCeiling), "%")
        if !cpuNote.isEmpty { print("       \(cpuNote)") }
        gate("unix syscalls /s", r.unixPerSec, s.unixPerProc * r.nproc + s.unixConst, "", digits: 0)
        gate("mach traps /s", r.machPerSec, s.machPerSec, "", digits: 0)
        gate("wakeups /s", r.wakeupsPerSec, s.wakeupsPerSec, "", digits: 2)
        print("       info: \(fmt(r.cswPerSec, 1)) csw/s, \(fmt(r.faultsPerSec, 0)) faults/s, "
              + "\(fmt(r.instructionsPerSec / 1e6, 1)) M instr/s, footprint \(fmt(r.footprintMB, 1)) MB, "
              + "nproc \(Int(r.nproc))")
        if s.capPercent > 0 {
            let err = abs(r.capAchieved - r.capTarget)
            let accurate = s.hot == 0 || err <= capTolerance
            print("  \(accurate ? "ok  " : "FAIL") cap accuracy               group got \(fmt(r.capAchieved))% "
                  + "at a \(fmt(r.capTarget, 0))% cap (± \(fmt(capTolerance, 0)))")
            if !accurate { fails.append("\(s.name): cap held \(fmt(r.capAchieved))% vs target \(fmt(r.capTarget, 0))%") }
            print("  \(r.capHeld ? "ok  " : "FAIL") cap still held at the end of the window")
            if !r.capHeld { fails.append("\(s.name): the cap was dropped during the window") }
            if s.hot > 0 {
                print("  \(r.capStoppedSomething ? "ok  " : "FAIL") cap actually suspended the hot burners")
                if !r.capStoppedSomething { fails.append("\(s.name): cap never suspended anything") }
            }
            print("  \(r.leftStopped == 0 ? "ok  " : "FAIL") nothing left suspended after uncap (\(r.leftStopped))")
            if r.leftStopped != 0 { fails.append("\(s.name): \(r.leftStopped) burner(s) left in SSTOP") }
        }
        return fails
    }

    private static func runChildProcess(exe: String, scenario: String, seconds: Double) -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        // Argument-domain defaults: shipping defaults, never written to disk.
        p.arguments = ["--selfcost-child", scenario, String(seconds),
                       "-autoTame", "NO", "-notifySlowProcesses", "YES", "-cpuThreshold", "25"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        let blank = Result(scenario: scenario, seconds: 0, nproc: 0, cpuPct: 0, unixPerSec: 0,
                           machPerSec: 0, wakeupsPerSec: 0, cswPerSec: 0, faultsPerSec: 0,
                           instructionsPerSec: 0, footprintMB: 0)
        do { try p.run() } catch {
            var r = blank; r.error = "could not start child: \(error)"; return r
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard let line = text.split(separator: "\n").last(where: { $0.hasPrefix("RESULT ") }),
              let r = try? JSONDecoder().decode(Result.self, from: Data(line.dropFirst(7).utf8)) else {
            var r = blank
            r.error = "child exited \(p.terminationStatus) without a result: "
                + text.split(separator: "\n").suffix(3).joined(separator: " | ")
            return r
        }
        return r
    }

    // MARK: child

    @MainActor
    static func runChild(_ args: [String]) -> Never {
        guard let i = args.firstIndex(of: "--selfcost-child"), i + 2 < args.count,
              let scenario = scenarios.first(where: { $0.name == args[i + 1] }),
              let seconds = Double(args[i + 2]) else {
            print("RESULT {}")
            exit(2)
        }
        // The real app's main thread runs at user-interactive QoS; measure there.
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)

        // Never touch the running app's state: private caps record, audit log,
        // and no asys state.
        let work = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("processx-selfcost-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        CapPersistence.url = work.appendingPathComponent("caps.json")
        Audit.logURL = work.appendingPathComponent("audit.log")
        AsysBridge.stateDirOverride = work.appendingPathComponent("asys", isDirectory: true)

        var result: Result
        if scenario.capPercent > 0 {
            result = runCapScenario(scenario, seconds: seconds, work: work)
        } else {
            result = runMonitorScenario(scenario, seconds: seconds)
        }
        result.scenario = scenario.name
        try? FileManager.default.removeItem(at: work)
        let json = String(data: (try? JSONEncoder().encode(result)) ?? Data(), encoding: .utf8) ?? "{}"
        print("RESULT " + json)
        fflush(stdout)
        exit(0)
    }

    private static func spin(_ seconds: Double) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private static func measureWindow(_ seconds: Double) -> Result {
        let n0 = processCount()
        let a = Usage.now()
        spin(seconds)
        let b = Usage.now()
        let n1 = processCount()
        let w = max(0.001, b.wall - a.wall)
        return Result(
            scenario: "", seconds: w, nproc: Double(n0 + n1) / 2,
            cpuPct: (b.cpuNs - a.cpuNs) / 1e9 / w * 100,
            unixPerSec: Double(b.unix - a.unix) / w,
            machPerSec: Double(b.mach - a.mach) / w,
            wakeupsPerSec: Double(b.wakeups &- a.wakeups) / w,
            cswPerSec: Double(b.csw - a.csw) / w,
            faultsPerSec: Double(b.faults - a.faults) / w,
            instructionsPerSec: Double(b.instructions &- a.instructions) / w,
            footprintMB: Double(b.footprint) / 1_048_576)
    }

    @MainActor
    private static func runMonitorScenario(_ s: Scenario, seconds: Double) -> Result {
        let m = Monitor()
        var keep: [Any] = []
        if s.name == "popover" {
            // A real window, on screen, drawn by AppKit and composited by the
            // window server — the same hosting the MenuBarExtra popover uses.
            // MenuContent's onAppear marks the menu open, exactly as in the app.
            // The main window is closed, as it is whenever only the menu is up
            // (WindowVisibilityReporter clears the flag). Monitor starts with
            // it set — the real app opens its window at launch — and before
            // 1.2.13 this regime left it so, charging the menu for window-only
            // work (per-pid GPU walk, 10 s volume query).
            m.setWindowVisible(false)
            NSApplication.shared.setActivationPolicy(.accessory)
            let host = NSHostingView(rootView: MenuContent(monitor: m))
            let size = host.fittingSize
            let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let win = NSWindow(contentRect: NSRect(x: screen.maxX - size.width - 8, y: screen.maxY - size.height - 8,
                                                   width: max(size.width, 300), height: max(size.height, 300)),
                               styleMask: [.borderless], backing: .buffered, defer: false)
            win.level = .popUpMenu
            win.isReleasedWhenClosed = false
            win.contentView = host
            win.orderFrontRegardless()
            keep.append(win)
        } else if s.name == "popover-model" {
            m.setWindowVisible(false)
            m.setMenuOpen(true)
        } else if s.name == "popover-raster" {
            // The window flag, not the menu flag: MenuContent's own onAppear and
            // onDisappear drive `menuOpen`, and ImageRenderer may fire them.
            m.setWindowVisible(true)
            var pending = false
            keep.append(m.objectWillChange.sink { _ in
                guard !pending else { return }
                pending = true
                DispatchQueue.main.async {
                    pending = false
                    let r = ImageRenderer(content: MenuContent(monitor: m, eager: true))
                    r.scale = 2
                    _ = r.nsImage
                }
            })
        } else {
            m.setWindowVisible(false)
            m.setMenuOpen(false)
        }
        spin(8)                              // warm-up: launch cost, first baselines
        let r = measureWindow(seconds)
        withExtendedLifetime(keep) {}
        return r
    }

    /// Spawn `hot` spinning and `idle` blocked `dd`s through a shell that
    /// exits, so launchd adopts them and they form one background group, then
    /// a watchdog that kills them all whatever happens to us.
    private static func spawnBurners(hot: Int, idle: Int, work: URL, lifetime: Double) -> [pid_t] {
        let fifo = work.appendingPathComponent("never-written").path
        _ = mkfifo(fifo, 0o600)
        let script = """
        i=0; while [ $i -lt \(hot) ]; do /bin/dd if=/dev/zero of=/dev/null bs=65536 </dev/null >/dev/null 2>&1 & echo $!; i=$((i+1)); done
        i=0; while [ $i -lt \(idle) ]; do /bin/dd if='\(fifo)' of=/dev/null </dev/null >/dev/null 2>&1 & echo $!; i=$((i+1)); done
        """
        let sh = Process()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = ["-c", script]
        let pipe = Pipe()
        sh.standardOutput = pipe
        sh.standardError = FileHandle.nullDevice
        guard (try? sh.run()) != nil else { return [] }
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        sh.waitUntilExit()
        let pids = String(decoding: out, as: UTF8.self).split(separator: "\n").compactMap { pid_t($0) }
        if !pids.isEmpty {
            let list = pids.map(String.init).joined(separator: " ")
            let dog = Process()
            dog.executableURL = URL(fileURLWithPath: "/bin/sh")
            dog.arguments = ["-c", "( sleep \(Int(lifetime)); kill -CONT \(list); kill -9 \(list) ) </dev/null >/dev/null 2>&1 &"]
            try? dog.run()
            dog.waitUntilExit()
        }
        return pids
    }

    private static func cpuTicks(_ pid: pid_t) -> UInt64 {
        var t = proc_taskinfo()
        let n = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &t, Int32(MemoryLayout<proc_taskinfo>.size))
        return n == Int32(MemoryLayout<proc_taskinfo>.size) ? t.pti_total_user &+ t.pti_total_system : 0
    }

    private static func isStopped(_ pid: pid_t) -> Bool {
        processBSDInfo(of: pid)?.pbi_status == Sampler.stoppedStatus
    }

    @MainActor
    private static func runCapScenario(_ s: Scenario, seconds: Double, work: URL) -> Result {
        var bad = Result(scenario: s.name, seconds: 0, nproc: 0, cpuPct: 0, unixPerSec: 0, machPerSec: 0,
                         wakeupsPerSec: 0, cswPerSec: 0, faultsPerSec: 0, instructionsPerSec: 0, footprintMB: 0)
        let pids = spawnBurners(hot: s.hot, idle: s.idle, work: work, lifetime: seconds + 90)
        let all = Set(pids)
        defer {
            for p in pids { _ = kill(p, SIGCONT); _ = kill(p, SIGKILL) }
        }
        guard pids.count == s.hot + s.idle else {
            bad.error = "spawned \(pids.count) of \(s.hot + s.idle) burners"
            return bad
        }

        let m = Monitor()
        m.setWindowVisible(false)
        m.setMenuOpen(false)

        // Wait for the sampler to see the whole group.
        var group: ProcGroup?
        for _ in 0..<20 {
            spin(0.5)
            m.tick()
            if let key = m.model.byPID[pids[0]]?.groupKey, let g = m.model.group(for: key),
               Set(g.procs.map(\.pid)).isSuperset(of: all) {
                group = g
                break
            }
        }
        guard let g = group else { bad.error = "burner group never appeared in the model"; return bad }
        if let why = m.capRefusal(g) { bad.error = "cap refused: \(why)"; return bad }
        m.setCap(g, percent: s.capPercent)
        guard m.isCapped(g.key) else { bad.error = "cap was not recorded"; return bad }

        spin(8)                              // let the controller converge
        let hotPids = Array(pids.prefix(s.hot))
        let t0 = hotPids.reduce(UInt64(0)) { $0 &+ cpuTicks($1) }
        let w0 = CFAbsoluteTimeGetCurrent()
        // Sample the duty cycle on a background thread: did any hot burner get
        // suspended during the window?
        final class Flag: @unchecked Sendable { var set = false }
        let sawStop = Flag()
        let probeDone = DispatchSemaphore(value: 0)
        if !hotPids.isEmpty {
            DispatchQueue.global(qos: .utility).async {
                for _ in 0..<100 {
                    if hotPids.contains(where: isStopped) { sawStop.set = true; break }
                    usleep(20_000)
                }
                probeDone.signal()
            }
        } else {
            probeDone.signal()
        }
        var r = measureWindow(seconds)
        let t1 = hotPids.reduce(UInt64(0)) { $0 &+ cpuTicks($1) }
        let w1 = CFAbsoluteTimeGetCurrent()
        probeDone.wait()

        r.capTarget = s.capPercent
        r.capAchieved = Double(t1 &- t0) * Sampler.ticksToNanos / 1e9 / max(0.001, w1 - w0) * 100
        r.capHeld = m.isCapped(g.key)
        r.capStoppedSomething = hotPids.isEmpty || sawStop.set

        m.clearCap(g)
        spin(1.0)
        r.leftStopped = pids.filter(isStopped).count
        return r
    }
}
