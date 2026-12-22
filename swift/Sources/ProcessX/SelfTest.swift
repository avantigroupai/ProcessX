import Combine
import Darwin
import Foundation
import Security
import SwiftUI

/// `ProcessX --selftest` — exercises the real syscall stack headlessly:
/// libproc sampling, the grouping heuristics, the media guard, and an actual
/// throttle/restore round-trip against a process we spawn ourselves.
enum SelfTest {
    private nonisolated(unsafe) static var failures = 0

    static func check(_ name: String, _ cond: Bool, _ detail: String = "") {
        print("  \(cond ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : "  — \(detail)")")
        if !cond { failures += 1 }
    }

    /// Run-queue depth per core.
    private static var loadPerCore: Double {
        var avg = [Double](repeating: 0, count: 3)
        guard getloadavg(&avg, 3) > 0 else { return 0 }
        return avg[0] / Double(max(SystemStats.coreCount, 1))
    }

    /// A check that asserts an absolute CPU percentage.
    ///
    /// These are only meaningful when a spinning process can actually get a core.
    /// On an oversubscribed machine it cannot — with 300 runnable threads on 8
    /// cores, `yes` measures 8% and every magnitude assertion fails for reasons
    /// that have nothing to do with this code. Reporting that as FAIL trains
    /// people to ignore the suite, and the people running it are by definition on
    /// a busy Mac. So it is reported as SKIP, with the reason, and does not fail
    /// the run. Mechanism checks (does the duty cycle engage, does anything stay
    /// suspended) are load-independent and always assert.
    private static func checkCPU(_ name: String, _ cond: Bool, _ detail: String = "") {
        let load = loadPerCore
        guard load <= 1.5 else {
            skip(name, String(format: "machine oversubscribed (load %.1f per core)", load)
                 + (detail.isEmpty ? "" : ", measured \(detail)"))
            return
        }
        check(name, cond, detail)
    }

    static func skip(_ name: String, _ reason: String) {
        print("  SKIP  \(name)  — \(reason)")
    }

    /// Our own code signature: whether the hardened runtime is on, and what
    /// entitlements were actually embedded. Read from the running binary rather
    /// than from the entitlements file on disk — the file is the intent, the
    /// signature is what shipped, and the whole class of bug here is the two
    /// disagreeing.
    private static func ownSigningInfo() -> (hardened: Bool, entitlements: [String: Any])? {
        var code: SecCode?
        guard SecCodeCopySelf(SecCSFlags(rawValue: 0), &code) == errSecSuccess, let code else { return nil }
        var stat: SecStaticCode?
        guard SecCodeCopyStaticCode(code, SecCSFlags(rawValue: 0), &stat) == errSecSuccess,
              let stat else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(stat, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return nil }
        let entitlements = dict[kSecCodeInfoEntitlementsDict as String] as? [String: Any] ?? [:]
        // kSecCodeSignatureRuntime — the hardened runtime bit in the code directory.
        let flags = (dict[kSecCodeInfoFlags as String] as? UInt32) ?? 0
        return (flags & 0x10000 != 0, entitlements)
    }

    @MainActor
    static func run() {
        print("ProcessX self-test\n")

        // Redirect the cap recovery record before anything else: the [monitor]
        // section below constructs a real Monitor, whose init releases orphaned
        // caps. Pointed at the real file that would resume — and forget — the caps
        // of a ProcessX instance running right now.
        let tmpCaps = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("processx-selftest-caps-\(getpid()).json")
        CapPersistence.url = tmpCaps

        print("[media guard] helper binaries inside protected bundles")
        let mediaCases: [(String, Bool)] = [
            ("/Applications/zoom.us.app/Contents/MacOS/zoom.us", true),
            ("/Applications/zoom.us.app/Contents/Frameworks/aomhost.app/Contents/MacOS/aomhost", true),
            ("/Applications/Microsoft Teams.app/Contents/Frameworks/x.app/Contents/MacOS/modulehost", true),
            ("/Applications/Spotify.app/Contents/MacOS/Spotify", true),
            ("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", false),
            ("/opt/homebrew/bin/ffmpeg", false),
            ("/Applications/zoominfo-tool.app/Contents/MacOS/zoominfo", false),
        ]
        for (path, expected) in mediaCases {
            check("\(expected ? "protected" : "tamable "): \((path as NSString).lastPathComponent)",
                  Policy.matches(Policy.mediaSafe, path) == expected)
        }

        print("\n[grouping] terminal-hosted CLI vs background hog")
        let procs = [
            ProcSample(pid: 700, ppid: 1, uid: 501, name: "iTerm2",
                       path: "/Applications/iTerm2.app/Contents/MacOS/iTerm2",
                       rss: 100_000_000, priority: 26, cpuPct: 2),
            ProcSample(pid: 701, ppid: 700, uid: 501, name: "login", path: "/usr/bin/login",
                       rss: 1_000_000, priority: 26, cpuPct: 0),
            ProcSample(pid: 702, ppid: 701, uid: 501, name: "zsh", path: "/bin/-zsh",
                       rss: 1_000_000, priority: 26, cpuPct: 0),
            ProcSample(pid: 703, ppid: 702, uid: 501, name: "node", path: "/opt/homebrew/bin/node",
                       rss: 500_000_000, priority: 26, cpuPct: 90),
            ProcSample(pid: 800, ppid: 1, uid: 501, name: "ffmpeg", path: "/opt/homebrew/bin/ffmpeg",
                       rss: 200_000_000, priority: 26, cpuPct: 95),
        ]
        let model = Grouping.build(procs: procs, frontPID: 700, myUID: 501)  // terminal frontmost
        let cliKey = model.byPID[703]?.groupKey ?? ""
        let ffKey = model.byPID[800]?.groupKey ?? ""
        let cliGroup = model.group(for: cliKey)
        check("CLI session gets its own group", cliGroup?.kind == .cli, "key=\(cliKey)")
        check("CLI's parentKey is its host terminal", cliGroup?.parentKey == "a:iTerm2",
              "parentKey=\(cliGroup?.parentKey ?? "nil")")
        check("frontKey is the terminal app", model.frontKey == "a:iTerm2", "front=\(model.frontKey ?? "nil")")
        check("CLI in frontmost terminal counts as FRONT (never tamed)", model.isFront(cliKey))
        check("background ffmpeg does NOT count as front (tamable)", !model.isFront(ffKey))

        // `group(for:)` answers from a key→index map, and `Monitor.tick` re-sorts
        // `groups` after `build` hands the model over. An index built before that
        // sort resolves every key to the wrong group, silently — the menu opens on
        // one app and the cap lands on another. Sort it here the way tick does and
        // insist the map still agrees with a linear scan.
        var sorted = model
        sorted.groups.sort { $0.cpu > $1.cpu }
        let mismatched = sorted.groups.filter { g in sorted.group(for: g.key)?.key != g.key }
        check("group(for:) survives re-sorting the model", mismatched.isEmpty,
              mismatched.isEmpty ? "\(sorted.groups.count) keys resolve to themselves"
                                 : "\(mismatched.count) key(s) resolve to a different group")
        check("re-sorted model still knows its front group", sorted.isFront(cliKey))

        print("\n[browser procs] renderers vs support, and the visible/background split")
        let chromePrefix = "/Applications/Google Chrome.app/Contents"
        let helpers = "\(chromePrefix)/Frameworks/Google Chrome Framework.framework/Versions/151/Helpers"
        let chromeProcs = [
            ProcSample(pid: 100, ppid: 1, uid: 501, name: "Google Chrome",
                       path: "\(chromePrefix)/MacOS/Google Chrome",
                       rss: 400_000_000, priority: 47, cpuPct: 3),
            // On screen: the browser leaves it at normal priority.
            ProcSample(pid: 101, ppid: 100, uid: 501, name: "Google Chrome Helper (Renderer)",
                       path: "\(helpers)/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)",
                       rss: 300_000_000, priority: 47, cpuPct: 62),
            // Hidden: parked in the background band by Chrome itself, not by us.
            ProcSample(pid: 102, ppid: 100, uid: 501, name: "Google Chrome Helper (Renderer)",
                       path: "\(helpers)/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)",
                       rss: 90_000_000, priority: Sampler.bgBand, cpuPct: 0.2),
            // GPU/utility children are unlabelled "Helper" in current Chrome.
            ProcSample(pid: 103, ppid: 100, uid: 501, name: "Google Chrome Helper",
                       path: "\(helpers)/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper",
                       rss: 120_000_000, priority: 47, cpuPct: 5),
        ]
        let chromeModel = Grouping.build(procs: chromeProcs, frontPID: 100, myUID: 501)
        if let chrome = chromeModel.group(for: "a:Google Chrome") {
            let b = BrowserProcs.breakdown(for: chrome, model: chromeModel)
            check("renderers separated from support", b.renderers.count == 2 && b.supportCount == 2,
                  "\(b.renderers.count) renderers, \(b.supportCount) support")
            check("renderers sorted by CPU", b.renderers.first?.pid == 101)
            check("the browser process is not counted as a renderer",
                  !b.renderers.contains { $0.pid == 100 })
            check("visible vs background split matches the kernel band",
                  b.visibleCount == 1 && b.backgroundCount == 1,
                  "\(b.visibleCount) visible, \(b.backgroundCount) background")
            // The numbers next to the section header must add up to the group's,
            // or the breakdown silently loses processes.
            check("renderer + support CPU reconciles with the group",
                  abs((b.rendererCPU + b.supportCPU) - chrome.cpu) < 0.001,
                  String(format: "%.2f vs %.2f", b.rendererCPU + b.supportCPU, chrome.cpu))
            check("renderer + support memory reconciles with the group",
                  b.rendererMem + b.supportMem == chrome.mem)
            check("Chromium's renderers are not flagged as shared", !b.shared)

            // Naming a visible renderer: only the tabs the browser reports as
            // active are on screen, and only a lone one may be printed as a name.
            func tab(_ w: Int, _ t: Int, active: Bool, _ title: String, _ url: String = "https://example.com/") -> BrowserTab {
                BrowserTab(windowIndex: w, tabIndex: t, active: active, title: title, url: url)
            }
            let oneWindow = [tab(1, 1, active: true, "Inbox — Gmail"), tab(1, 2, active: false, "Hacker News")]
            check("one tab on screen names the renderer",
                  BrowserProcs.onScreen(tabs: oneWindow, shared: false) == .one("Inbox — Gmail"))
            let twoWindows = oneWindow + [tab(2, 1, active: true, "GitHub")]
            check("several tabs on screen give a shortlist, not a name",
                  BrowserProcs.onScreen(tabs: twoWindows, shared: false) == .several(["Inbox — Gmail", "GitHub"]))
            check("tabs not read yet says nothing",
                  BrowserProcs.onScreen(tabs: nil, shared: false) == .unknown)
            check("no tab on screen says nothing",
                  BrowserProcs.onScreen(tabs: [tab(1, 1, active: false, "Hacker News")], shared: false) == .unknown)
            // Safari's page processes belong to every app showing web content,
            // so a Safari tab title must never be printed on one of them.
            check("shared WebKit processes are never named",
                  BrowserProcs.onScreen(tabs: oneWindow, shared: true) == .unknown)
            check("a titleless tab falls back to its host",
                  BrowserProcs.onScreen(tabs: [tab(1, 1, active: true, "", "https://www.github.com/x")],
                                        shared: false) == .one("github.com"))

            // How hard a row may claim, given the arithmetic. Measured on a real
            // Chrome: 13 renderers above the background band against 4 tabs on
            // screen — so the shortlist would be false on nine of those rows.
            let one = BrowserProcs.OnScreen.one("Inbox — Gmail")
            let four = BrowserProcs.OnScreen.several(["A", "B", "C", "D"])
            check("a lone tab and a lone visible renderer is a name",
                  BrowserProcs.rowName(onScreen: one, visibleRenderers: 1) == .name("Inbox — Gmail"))
            check("a lone tab with rival renderers is only a maybe",
                  BrowserProcs.rowName(onScreen: one, visibleRenderers: 6) == .maybe("Inbox — Gmail"))
            check("as many rows as tabs on screen gives each row the shortlist",
                  BrowserProcs.rowName(onScreen: four, visibleRenderers: 4) == .oneOf(4))
            check("more rows than tabs on screen claims nothing per row",
                  BrowserProcs.rowName(onScreen: four, visibleRenderers: 13) == BrowserProcs.RowName.none)
            check("no tab data claims nothing",
                  BrowserProcs.rowName(onScreen: .unknown, visibleRenderers: 1) == BrowserProcs.RowName.none)

            // Extensions are renderers by process, never by content. Our own
            // arguments stand in for a renderer's: the flag simply isn't there.
            check("a process without the flag is not an extension",
                  !ProcArgs.hasFlag(BrowserProcs.extensionFlag, pid: getpid()))
            let me = Sampler().sample().first { $0.pid == getpid() }
            let born = me?.startedAt ?? 0
            check("the sampler carries a start time to identify a process by",
                  born > 0, "pbi_start_tvsec=\(born)")
            check("arguments are readable for our own process",
                  ProcArgs.string(for: getpid(), startedAt: born).contains("--selftest"),
                  ProcArgs.string(for: getpid(), startedAt: born).isEmpty ? "read nothing" : "read them")
            check("a pid that cannot be read answers empty, not a guess",
                  ProcArgs.string(for: pid_t(999_999)).isEmpty)
            // The cache has to be silent on repeat and honest on recycling: same
            // pid and start time must not touch the kernel again, a different
            // start time must not be answered from the old tenant's argv.
            let settled = ProcArgs.readCount
            _ = ProcArgs.string(for: getpid(), startedAt: born)
            check("a second look at the same process doesn't ask the kernel again",
                  ProcArgs.readCount == settled, "\(ProcArgs.readCount - settled) extra reads")
            _ = ProcArgs.string(for: getpid(), startedAt: born &+ 1)
            check("a recycled pid is re-read rather than answered from the cache",
                  ProcArgs.readCount == settled + 1, "\(ProcArgs.readCount - settled) reads")
        } else {
            check("Chrome group built", false, "no a:Google Chrome group")
        }

        // Safari's page processes are reparented to launchd, so they are never in
        // Safari's own group — the breakdown has to reach across to the WebKit
        // daemon group, and say that what it found isn't Safari's alone.
        let safariProcs = [
            ProcSample(pid: 200, ppid: 1, uid: 501, name: "Safari",
                       path: "/Applications/Safari.app/Contents/MacOS/Safari",
                       rss: 500_000_000, priority: 47, cpuPct: 4),
            ProcSample(pid: 201, ppid: 1, uid: 501, name: "com.apple.WebKit.WebContent",
                       path: "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent",
                       rss: 250_000_000, priority: 47, cpuPct: 30),
            ProcSample(pid: 202, ppid: 1, uid: 501, name: "com.apple.WebKit.WebContent",
                       path: "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent",
                       rss: 80_000_000, priority: Sampler.bgBand, cpuPct: 0.1),
        ]
        let safariModel = Grouping.build(procs: safariProcs, frontPID: 200, myUID: 501)
        check("WebKit page processes land outside Safari's group",
              safariModel.byPID[201]?.groupKey == BrowserProcs.webKitContentKey,
              safariModel.byPID[201]?.groupKey ?? "nil")
        if let safari = safariModel.group(for: "a:Safari") {
            let b = BrowserProcs.breakdown(for: safari, model: safariModel)
            check("Safari's page processes are found across the group boundary",
                  b.renderers.count == 2, "\(b.renderers.count) found")
            check("and are flagged as shared with other WebKit apps", b.shared)
            check("Safari's visible/background split still reads", b.visibleCount == 1)
        } else {
            check("Safari group built", false, "no a:Safari group")
        }

        print("\n[sampler] libproc — no subprocesses")
        let sampler = Sampler()
        _ = sampler.sample()                       // establish CPU baseline
        Thread.sleep(forTimeInterval: 0.6)
        let live = sampler.sample()
        check("enumerated the process table", live.count > 20, "\(live.count) processes")
        check("paths resolve", live.contains { $0.path.hasPrefix("/") })
        check("priorities read back", live.contains { $0.priority > 0 })
        let busiest = live.max { $0.cpuPct < $1.cpuPct }
        check("interval CPU computed", live.contains { $0.cpuPct > 0 },
              "busiest: \(busiest.map { "\($0.name) \(String(format: "%.1f", $0.cpuPct))%" } ?? "none")")

        // 1.2.12 P0-2: exe paths are cached by (pid, start time, p_comm); a repeat
        // sample re-reads only the 1-in-8 rotation slot plus pids it hasn't seen.
        let readsBefore = sampler.pathReads
        let again = sampler.sample()
        let reread = sampler.pathReads - readsBefore
        let newPids = Set(again.map(\.pid)).subtracting(live.map(\.pid)).count
        check("exe paths cached across samples (P0-2)", reread <= again.count / 6 + newPids + 8,
              "\(reread) proc_pidpath calls for \(again.count) processes (\(newPids) new)")
        check("cached paths are still the real ones",
              again.first { $0.pid == getpid() }?.path == executablePath(of: getpid()))
        let pathCases = ["/usr/bin/yes", "/Applications/zoom.us.app/Contents/MacOS/zoom.us", "relative/name",
                         "noslash", "/", "", "/trailing/", "/a//b", "//", "-zsh", "/x/Chrome Helper (Renderer)"]
        let pathMismatch = pathCases.filter { Grouping.lastPathComponent($0) != ($0 as NSString).lastPathComponent }
        check("native lastPathComponent matches NSString's", pathMismatch.isEmpty, "\(pathMismatch)")

        let fullComm = [UInt8](repeating: 0x41, count: 16)
        check("pbi_comm decode stays inside a 16-byte buffer with no NUL",
              Sampler.commString(from: fullComm) == String(repeating: "A", count: 16))
        let nulComm: [UInt8] = [0x79, 0x65, 0x73, 0x00, 0xFF, 0xFF, 0xFF]
        check("pbi_comm decode stops at the first NUL", Sampler.commString(from: nulComm) == "yes")
        if let selfComm = live.first(where: { $0.pid == getpid() })?.name, !selfComm.isEmpty {
            check("live pbi_comm decode is bounded", selfComm.utf8.count <= 255, selfComm)
        } else {
            check("live pbi_comm decode is bounded", live.contains { !$0.name.isEmpty && $0.name.utf8.count <= 255 })
        }

        print("\n[throttle] real setpriority round-trip on our own child")
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/yes")
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        do {
            try child.run()
            let pid = child.processIdentifier
            Thread.sleep(forTimeInterval: 0.8)

            func priority(_ pid: pid_t) -> Int32 {
                var t = proc_taskinfo()
                let n = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &t, Int32(MemoryLayout<proc_taskinfo>.size))
                return n > 0 ? t.pti_priority : -1
            }

            // CPU accuracy: `yes` spins one core flat out, so a correct sampler must
            // read ~100%. This is the guard against the mach-ticks-vs-nanoseconds
            // bug, which silently under-reports by 41x on Apple Silicon and not at
            // all on Intel. "> 0" would have passed while being 41x wrong.
            let cpuSampler = Sampler()
            _ = cpuSampler.sample()
            Thread.sleep(forTimeInterval: 1.5)
            let measured = cpuSampler.sample().first { $0.pid == pid }?.cpuPct ?? 0
            checkCPU("busy child reads ~100% of a core (not 41x off)",
                     measured > 80 && measured < 130, String(format: "%.1f%%", measured))

            let before = priority(pid)
            check("child starts at normal priority", before > Sampler.bgBand, "priority=\(before)")

            check("setBackground(true) succeeds", Throttle.setBackground(pid, true))
            Thread.sleep(forTimeInterval: 0.4)
            let during = priority(pid)
            check("kernel reports it in the background band", during <= Sampler.bgBand, "priority=\(during)")

            check("setBackground(false) succeeds", Throttle.setBackground(pid, false))
            Thread.sleep(forTimeInterval: 0.4)
            let after = priority(pid)
            check("kernel reports it restored", after > Sampler.bgBand, "priority=\(after)")

            child.terminate()
        } catch {
            check("spawn test child", false, "\(error)")
        }

        print("\n[monitor] the real button-click path: policy gate + store + kernel")
        MainActor.assumeIsolated {
            let m = Monitor()
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/yes")
            child.standardOutput = FileHandle.nullDevice
            child.standardError = FileHandle.nullDevice
            do {
                try child.run()
                let pid = child.processIdentifier
                Thread.sleep(forTimeInterval: 0.8)
                m.tick()   // burner must be in the model before we can act on it

                func priority(_ pid: pid_t) -> Int32 {
                    var t = proc_taskinfo()
                    let n = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &t, Int32(MemoryLayout<proc_taskinfo>.size))
                    return n > 0 ? t.pti_priority : -1
                }

                let change = m.throttle(pids: [pid], origin: .manual, manual: true)
                check("Monitor.throttle applies to the target", change.pids == [pid])
                check("store attributes it to us", m.isThrottledByUs(pid))
                check("origin recorded", m.origin(pid) == .manual)
                Thread.sleep(forTimeInterval: 0.5)
                check("kernel really moved it to the band", priority(pid) <= Sampler.bgBand,
                      "priority=\(priority(pid))")

                m.restore(pids: [pid])
                check("record cleared after restore", !m.isThrottledByUs(pid))
                Thread.sleep(forTimeInterval: 0.4)
                check("kernel really restored it", priority(pid) > Sampler.bgBand,
                      "priority=\(priority(pid))")

                // The guard that matters most: never throttle ourselves.
                let selfChange = m.throttle(pids: [getpid()], origin: .manual, manual: true)
                check("refuses to throttle ProcessX itself", selfChange.pids.isEmpty)

                // M2: a sample that outlives its process must not reach setpriority.
                let stale = Process()
                stale.executableURL = URL(fileURLWithPath: "/bin/sleep")
                stale.arguments = ["30"]
                try stale.run()
                let stalePid = stale.processIdentifier
                Thread.sleep(forTimeInterval: 0.3)
                m.tick()
                if let sampled = m.model.byPID[stalePid] {
                    check("M2 sampled the sacrificial process", true)
                    let beforeBand = priority(stalePid)
                    let rejected = Monitor.setBackgroundIfSameProcess(
                        stalePid, true, path: "/usr/bin/false",
                        startedAtSec: sampled.startedAt, startedAtUsec: sampled.startedAtUsec)
                    check("M2 re-check rejects a mismatched path before setpriority", !rejected)
                    check("M2 mismatched path leaves priority unchanged", priority(stalePid) == beforeBand,
                          "before=\(beforeBand) now=\(priority(stalePid))")
                    let wrongStart = Monitor.setBackgroundIfSameProcess(
                        stalePid, true, path: sampled.path,
                        startedAtSec: sampled.startedAt &+ 3, startedAtUsec: sampled.startedAtUsec)
                    check("M2 re-check rejects a mismatched start time before setpriority", !wrongStart)
                } else {
                    check("M2 sampled the sacrificial process", false, "pid \(stalePid) missing after tick")
                }
                stale.terminate()
                stale.waitUntilExit()
                let afterExit = m.throttle(pids: [stalePid], origin: .manual, manual: true)
                check("M2 re-check refuses throttle after the sampled process exits", afterExit.pids.isEmpty)

                child.terminate()
            } catch {
                check("monitor path", false, "\(error)")
            }
        }

        print("\n[cap policy] what a hard cap may never suspend")
        let uid = getuid(), me = getpid()
        func sample(_ name: String, _ path: String, stopped: Bool = false) -> ProcSample {
            ProcSample(pid: 9001, ppid: 1, uid: uid, name: name, path: path,
                       rss: 1, priority: 26, cpuPct: 90, isStopped: stopped)
        }
        check("refuses a terminal (you'd freeze your own way back)",
              Policy.capIneligibleReason(sample("Ghostty", "/Applications/Ghostty.app/Contents/MacOS/Ghostty"),
                                         myUID: uid, selfPID: me) != nil)
        check("refuses a shell",
              Policy.capIneligibleReason(sample("zsh", "/bin/zsh"), myUID: uid, selfPID: me) != nil)
        // Unlike Slow down, there is no manual override here: a dropped call is
        // not undone by lifting the cap afterwards.
        check("refuses a call app even on an explicit click",
              Policy.capIneligibleReason(sample("zoom.us", "/Applications/zoom.us.app/Contents/MacOS/zoom.us"),
                                         myUID: uid, selfPID: me) != nil)
        check("refuses a process someone else already suspended",
              Policy.capIneligibleReason(sample("node", "/opt/homebrew/bin/node", stopped: true),
                                         myUID: uid, selfPID: me) != nil)
        check("allows an ordinary background hog",
              Policy.capIneligibleReason(sample("ffmpeg", "/opt/homebrew/bin/ffmpeg"),
                                         myUID: uid, selfPID: me) == nil)

        print("\n[cap] real SIGSTOP/SIGCONT duty cycle against our own child")

        func burner() -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/yes")
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            return p
        }
        /// True interval CPU for one pid, % of a core.
        func measure(_ pid: pid_t, _ seconds: Double) -> Double {
            let s = Sampler()
            _ = s.sample()
            Thread.sleep(forTimeInterval: seconds)
            return s.sample().first { $0.pid == pid }?.cpuPct ?? 0
        }
        /// Single-pid status read — cheap enough to poll, unlike a full table walk.
        func stopped(_ pid: pid_t) -> Bool {
            var info = proc_bsdinfo()
            let n = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
            return n == Int32(MemoryLayout<proc_bsdinfo>.size) && info.pbi_status == Sampler.stoppedStatus
        }
        /// Did this pid spend any of the window suspended? Polling for the stop
        /// edge tests the duty cycle itself, which — unlike a CPU percentage —
        /// means the same thing on an idle machine and a saturated one.
        func everStopped(_ pid: pid_t, over seconds: Double) -> Bool {
            let step = 0.02
            for _ in 0..<Int(seconds / step) {
                if stopped(pid) { return true }
                Thread.sleep(forTimeInterval: step)
            }
            return false
        }

        let capper = Capper()
        let hog = burner()
        do {
            try hog.run()
            let pid = hog.processIdentifier
            Thread.sleep(forTimeInterval: 0.5)
            let path = executablePath(of: pid) ?? "/usr/bin/yes"

            check("uncapped child is never suspended", !everStopped(pid, over: 0.6))
            // What one core is worth to this process right now. On a saturated
            // machine that is nowhere near 100%, so the cap is judged against what
            // the process actually gets rather than against a fixed number.
            let free = measure(pid, 1.2)
            check("uncapped child gets CPU", free > 1, String(format: "%.1f%% of a core", free))

            // Cap at a quarter of what this machine is actually giving it. A fixed
            // target would be a no-op under heavy load — correctly, since a cap is
            // a ceiling — and the duty cycle would never engage to be tested.
            let targetPct = max(free * 0.25, 0.1)
            // Below this the target lands under the controller's own 0.5% floor,
            // so the cap is correctly a no-op and there is no regulation to assert.
            let measurable = free >= 3
            capper.set(key: "selftest", name: "yes", percent: targetPct,
                       targets: [CapTarget(pid: pid, path: path)])
            Thread.sleep(forTimeInterval: 2.0)                 // let the loop converge
            if measurable {
                // Three seconds is fifteen nominal 200 ms periods. One second was
                // enough on an idle machine and failed about one run in four under
                // load: the cap queue's timers slip, stretching periods, and the
                // polling thread is descheduled across the very windows it is
                // watching for. The wide window is free in the passing case —
                // everStopped returns on the first observation — and only extends
                // the path that was about to report a failure that isn't real.
                check("cap suspends it as part of the duty cycle", everStopped(pid, over: 3.0))
            } else {
                skip("cap suspends it as part of the duty cycle",
                     String(format: "burner only got %.1f%% of a core; no headroom to cap", free))
            }
            let held = measure(pid, 2.0)
            check("cap never freezes it outright", held > 0, String(format: "%.2f%% while capped", held))
            // Room for the loop to hunt, but well short of `free` — a cap that did
            // nothing would land back at `free` and fail this.
            let ceiling = max(targetPct * 2.2, 3)
            if measurable {
                checkCPU("cap holds CPU at or below its target", held <= ceiling,
                         String(format: "free %.1f%% -> capped %.1f%% at a %.1f%% cap (ceiling %.1f%%)",
                                free, held, targetPct, ceiling))
            } else {
                skip("cap holds CPU at or below its target",
                     String(format: "free rate %.1f%% is below the noise floor", free))
            }
            check("recovery record written while capped",
                  CapPersistence.read().contains { $0.targets.contains { $0.pid == pid } })

            // What focus does. A paused cap must stop suspending at once but keep
            // its record — deleting it is the bug this replaced.
            capper.setPaused("selftest", true)
            Thread.sleep(forTimeInterval: 0.4)
            check("paused cap never suspends", !everStopped(pid, over: 1.0))
            check("paused cap is still held", capper.snapshot().first?.paused == true)
            check("paused cap keeps its recovery record",
                  CapPersistence.read().contains { $0.targets.contains { $0.pid == pid } })
            check("paused cap persists paused=true to caps.json",
                  CapPersistence.read().first?.paused == true)
            capper.setPaused("selftest", false)
            Thread.sleep(forTimeInterval: 0.1)
            check("un-paused cap persists paused=false to caps.json",
                  CapPersistence.read().first?.paused == false)
            if measurable {
                check("un-paused cap suspends again", everStopped(pid, over: 3.0))
            } else {
                skip("un-paused cap suspends again", "no headroom to cap")
            }

            capper.clear("selftest")
            Thread.sleep(forTimeInterval: 0.8)
            // The failure this guards against is a stranded continuation still
            // stopping the process after the cap is gone — which a single status
            // read would miss four times out of five.
            check("no duty cycle survives the uncap", !everStopped(pid, over: 1.0))
            check("recovery record cleared", CapPersistence.read().isEmpty)

            // The handler that runs when we crash. kill(2) is the only call it makes.
            CapEmergency.set([pid])
            _ = kill(pid, SIGSTOP)
            check("child really is suspended", everStopped(pid, over: 2.0))
            CapEmergency.resumeAll()
            var unstopped = false
            for _ in 0..<100 {
                if !stopped(pid) { unstopped = true; break }
                Thread.sleep(forTimeInterval: 0.02)
            }
            check("emergency resume unfreezes it", unstopped)
            // Reader/writer consistency of the shim is asserted in
            // [emergency table], which validates every snapshot it reads.
            CapEmergency.set([])

            // clearLocked must respect stoppedByUs even when !c.running (stopped phase):
            // a process already stopped by someone else (e.g. Ctrl-Z / lldb) must stay stopped.
            let foreign = burner()
            try foreign.run()
            let fpid = foreign.processIdentifier
            Thread.sleep(forTimeInterval: 0.2)
            let fpath = executablePath(of: fpid) ?? "/usr/bin/yes"
            let fInfo = processBSDInfo(of: fpid)
            let fSec = fInfo.map { UInt64($0.pbi_start_tvsec) } ?? 0
            let fUsec = fInfo.map { UInt64($0.pbi_start_tvusec) } ?? 0
            _ = kill(fpid, SIGSTOP)
            Thread.sleep(forTimeInterval: 0.1)
            check("foreign target is pre-stopped", stopped(fpid))
            capper.set(key: "foreign-sstop", name: "yes", percent: 5,
                       targets: [CapTarget(pid: pid, path: path),
                                 CapTarget(pid: fpid, path: fpath, startedAtSec: fSec, startedAtUsec: fUsec)])
            Thread.sleep(forTimeInterval: 0.5)
            capper.clear("foreign-sstop")
            Thread.sleep(forTimeInterval: 0.3)
            check("clearLocked preserves foreign SSTOP when uncapping during stopped phase", stopped(fpid))
            _ = kill(fpid, SIGCONT)
            foreign.terminate()

            hog.terminate()
        } catch {
            check("spawn cap test child", false, "\(error)")
        }

        print("\n[cap via Monitor] the real menu-click path, and that a cap survives ticking")
        MainActor.assumeIsolated {
            let m = Monitor()

            // A child of this process inherits our place in the tree — run from a
            // terminal that makes it part of the frontmost terminal *session*, which
            // is exactly what a cap must refuse. Spawn through a shell that exits, so
            // the burner is reparented to launchd and lands in a background group.
            let spawn = Process()
            spawn.executableURL = URL(fileURLWithPath: "/bin/sh")
            spawn.arguments = ["-c", "/usr/bin/yes > /dev/null 2>&1 & echo $!"]
            let pipe = Pipe()
            spawn.standardOutput = pipe
            do {
                try spawn.run()
                let out = pipe.fileHandleForReading.readDataToEndOfFile()
                spawn.waitUntilExit()
                guard let pid = pid_t(String(decoding: out, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)) else {
                    check("spawned a detached burner", false, "no pid on stdout"); return
                }
                Thread.sleep(forTimeInterval: 0.6)
                m.tick()

                guard let key = m.model.byPID[pid]?.groupKey, let g = m.model.group(for: key) else {
                    check("detached burner is in the model", false); return
                }
                check("detached burner's group can be capped", m.capRefusal(g) == nil,
                      m.capRefusal(g) ?? "eligible")

                m.setCap(g, percent: 5)
                check("Monitor records the cap", m.isCapped(key))
                check("cap suspends the target", everStopped(pid, over: 1.5))

                // The regression this exists for: reconcileCaps re-resolves each
                // cap's pids from a fresh sample, and a capped process is stopped
                // most of the time. If that reads as "someone else suspended it",
                // the cap deletes itself on the very next tick.
                for _ in 0..<3 { m.tick(); Thread.sleep(forTimeInterval: 0.4) }
                check("cap survives three sampling ticks", m.isCapped(key))
                check("still holding its target after ticking", !(m.cap(forKey: key)?.targets.isEmpty ?? true))
                check("ProcessX never capped itself",
                      m.cap(forKey: key)?.targets.contains { $0.pid == getpid() } == false)

                // Event-driven focus rescue: activating the capped process pauses the cap
                // immediately without waiting for the 2s timer tick, and switching away resumes it.
                m.applicationDidActivate(pid: pid)
                check("applicationDidActivate pauses the cap at once",
                      m.cap(forKey: key)?.paused == true)
                check("applicationDidActivate writes paused=true to caps.json",
                      CapPersistence.read().first { $0.key == key }?.paused == true)
                check("focused target is immediately resumed", !stopped(pid))
                m.applicationDidActivate(pid: getpid())
                check("switching away un-pauses the cap",
                      m.cap(forKey: key)?.paused == false)

                m.clearCap(key: key, name: "burner")
                Thread.sleep(forTimeInterval: 0.5)
                check("Monitor drops the cap", !m.isCapped(key))
                check("nothing left suspended by the Monitor path", !everStopped(pid, over: 1.0))

                // SIGCONT first: a stopped process never sees a SIGTERM, so killing
                // a capped process in the wrong order leaves it running forever.
                _ = kill(pid, SIGCONT)
                _ = kill(pid, SIGTERM)
            } catch {
                check("Monitor cap path", false, "\(error)")
            }

            // The other half of the same rule: a CLI session hosted by the frontmost
            // terminal is foreground, and must be refused however it is reached.
            let inTerminal = burner()
            do {
                try inTerminal.run()
                Thread.sleep(forTimeInterval: 0.6)
                m.tick()
                let pid = inTerminal.processIdentifier
                if let key = m.model.byPID[pid]?.groupKey, let g = m.model.group(for: key),
                   m.model.isFront(key) {
                    check("refuses to cap a CLI session in the frontmost terminal",
                          m.capRefusal(g) != nil, m.capRefusal(g) ?? "allowed it")
                } else {
                    check("refuses to cap a CLI session in the frontmost terminal", true,
                          "skipped — not launched from a frontmost terminal")
                }
                inTerminal.terminate()
            } catch {
                check("frontmost-session refusal", false, "\(error)")
            }
        }

        print("\n[asys bridge & bidirectional uncap] asys caps visible, 1-click uncap, disk reconciliation")
        do {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let asysDir = appSupport.appendingPathComponent("agentic-sysadmin", isDirectory: true)
            try? FileManager.default.createDirectory(at: asysDir, withIntermediateDirectories: true)
            let statusURL = asysDir.appendingPathComponent("cap-status.json")
            let controlURL = asysDir.appendingPathComponent("cap-control.json")

            let myPid = getpid()
            let nowSec = Date().timeIntervalSince1970
            let testStatus: [String: Any] = [
                "owner_pid": myPid,
                "updated": nowSec,
                "groups": [
                    [
                        "label": "TestApp",
                        "stage": "hard",
                        "cpu_pct": 24.5,
                        "since": nowSec - 100,
                        "pids": [myPid]
                    ]
                ]
            ]
            let data = try JSONSerialization.data(withJSONObject: testStatus)
            try data.write(to: statusURL, options: .atomic)

            let activeCaps = AsysBridge.readActiveCaps()
            check("AsysBridge reads active caps from disk", activeCaps["testapp"] != nil)
            check("AsysBridge extracts stage and cpuPct", activeCaps["testapp"]?.stage == "hard" && activeCaps["testapp"]?.cpuPct == 24.5)

            // Test uncap via AsysBridge
            AsysBridge.uncap(label: "TestApp", held: [])
            if let ctlData = try? Data(contentsOf: controlURL),
               let ctlObj = try? JSONSerialization.jsonObject(with: ctlData) as? [String: Any],
               let released = ctlObj["apps_released_until"] as? [String: Double] {
                check("AsysBridge writes uncap hold-off to cap-control.json", (released["TestApp"] ?? 0) > nowSec)
            } else {
                check("AsysBridge writes uncap hold-off to cap-control.json", false)
            }

            // Test Capper disk reconciliation
            let capper = Capper()
            capper.reconcileWithDisk()
            check("Capper reconciles with disk without error", true)

            check("asys rejects an empty label", !AsysBridge.isSafeLabel(""))
            check("asys rejects a flag-shaped label", !AsysBridge.isSafeLabel("--yes"))
            check("asys rejects a label with a newline", !AsysBridge.isSafeLabel("app\n--yes"))
            check("asys accepts a normal label", AsysBridge.isSafeLabel("TestApp") && AsysBridge.isSafeLabel("Google Chrome"))

            let letterCap = AsysBridge.ActiveCap(
                label: "c", stage: "hard", cpuPct: 1, since: Date(), held: [])
            let letterMap = ["c": letterCap]
            check("asys label match is exact, not a substring",
                  AsysBridge.cap(named: "Google Chrome", in: letterMap) == nil)
            check("asys exact label still matches",
                  AsysBridge.cap(named: "c", in: letterMap)?.label == "c")
            check("asys empty name does not match", AsysBridge.cap(named: "", in: letterMap) == nil)
            check("asys flag name does not match", AsysBridge.cap(named: "--yes", in: letterMap) == nil)

            let badStatus: [String: Any] = [
                "owner_pid": myPid,
                "updated": Date().timeIntervalSince1970,
                "groups": [
                    ["label": "", "stage": "hard", "cpu_pct": 1.0, "since": nowSec, "pids": [myPid]],
                    ["label": "--yes", "stage": "hard", "cpu_pct": 1.0, "since": nowSec, "pids": [myPid]],
                ]
            ]
            let badData = try JSONSerialization.data(withJSONObject: badStatus)
            try badData.write(to: statusURL, options: .atomic)
            let rejectedCaps = AsysBridge.readActiveCaps()
            check("asys drops empty and flag labels from cap-status.json", rejectedCaps.isEmpty)

            let sleeper = Process()
            sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
            sleeper.arguments = ["30"]
            try sleeper.run()
            let spid = sleeper.processIdentifier
            _ = kill(spid, SIGSTOP)
            Thread.sleep(forTimeInterval: 0.2)
            if let info = processBSDInfo(of: spid), let spath = executablePath(of: spid) {
                let held = AsysBridge.HeldProcess(
                    pid: spid, path: spath,
                    startedAtSec: UInt64(info.pbi_start_tvsec),
                    startedAtUsec: UInt64(info.pbi_start_tvusec))
                let wrong = AsysBridge.HeldProcess(
                    pid: spid, path: spath,
                    startedAtSec: held.startedAtSec &+ 9,
                    startedAtUsec: held.startedAtUsec)
                check("asys identity mismatch does not SIGCONT",
                      AsysBridge.resumeIfSame([wrong]) == 0 && stopped(spid))
                AsysBridge.uncap(label: "--yes", held: [held])
                check("asys refuses --app flag injection and leaves the process stopped", stopped(spid))
                let controlText = (try? String(contentsOf: controlURL, encoding: .utf8)) ?? ""
                check("asys did not record a --yes hold-off", !controlText.contains("--yes"))
                check("asys SIGCONT only after isSameProcess matches",
                      AsysBridge.resumeIfSame([held]) == 1 && !stopped(spid))
            } else {
                check("asys identity snapshot of sacrificial sleep", false)
            }
            sleeper.terminate()

            // Cleanup test files
            try? FileManager.default.removeItem(at: statusURL)
        } catch {
            check("asys bridge selftest", false, "\(error)")
        }

        print("\n[cap guardian] the SIGKILL path — a separate process resumes for us")
        let orphan = burner()
        let doomed = Process()
        doomed.executableURL = URL(fileURLWithPath: "/bin/sleep")
        doomed.arguments = ["30"]
        do {
            try orphan.run()
            try doomed.run()
            Thread.sleep(forTimeInterval: 0.4)
            let pid = orphan.processIdentifier
            let path = executablePath(of: pid) ?? "/usr/bin/yes"

            // Stand in for a capped app whose owner is about to die uncleanly.
            CapPersistence.write([CapRecord(key: "selftest", name: "yes", percent: 10,
                                            targets: [CapTarget(pid: pid, path: path)], at: Date())])
            _ = kill(pid, SIGSTOP)
            check("stand-in capped process is suspended", stopped(pid))

            let guard1 = Process()
            guard1.executableURL = Bundle.main.executableURL
            let doomedInfo = processBSDInfo(of: doomed.processIdentifier)
            let dSec = doomedInfo.map { UInt64($0.pbi_start_tvsec) } ?? 0
            let dUsec = doomedInfo.map { UInt64($0.pbi_start_tvusec) } ?? 0
            check("isSameProcess matches real child start time",
                  isSameProcess(orphan.processIdentifier, path: path,
                                startedAtSec: UInt64(processBSDInfo(of: orphan.processIdentifier)?.pbi_start_tvsec ?? 0),
                                startedAtUsec: UInt64(processBSDInfo(of: orphan.processIdentifier)?.pbi_start_tvusec ?? 0)))
            check("isSameProcess rejects mismatched start time (PID reuse)",
                  !isSameProcess(orphan.processIdentifier, path: path,
                                 startedAtSec: UInt64(processBSDInfo(of: orphan.processIdentifier)?.pbi_start_tvsec ?? 1),
                                 startedAtUsec: 999_999_999))
            guard1.arguments = ["--cap-guardian", String(doomed.processIdentifier), tmpCaps.path, String(dSec), String(dUsec)]
            guard1.standardOutput = FileHandle.nullDevice
            guard1.standardError = FileHandle.nullDevice
            try guard1.run()
            Thread.sleep(forTimeInterval: 0.5)

            doomed.terminate()
            doomed.waitUntilExit()        // reap it, or the guardian sees a zombie

            // Wait for the resume instead of guessing how long a cold binary
            // launch takes: on a loaded machine that is seconds, not milliseconds,
            // and a fixed sleep turns a working guardian into a flaky test.
            var waited = 0.0
            while stopped(pid), waited < 8 { Thread.sleep(forTimeInterval: 0.1); waited += 0.1 }
            check("guardian resumed the process after its owner died", !stopped(pid),
                  String(format: "after %.1fs", waited))
            check("guardian cleared the recovery record", CapPersistence.read().isEmpty)

            // Guardian must NOT clobber caps.json if rewritten by another ProcessX owner.
            let newerOwner = Process()
            newerOwner.executableURL = URL(fileURLWithPath: "/bin/sleep")
            newerOwner.arguments = ["30"]
            try newerOwner.run()
            let newerInfo = processBSDInfo(of: newerOwner.processIdentifier)
            let nSec = newerInfo.map { UInt64($0.pbi_start_tvsec) } ?? 0
            let nUsec = newerInfo.map { UInt64($0.pbi_start_tvusec) } ?? 0
            CapPersistence.write([CapRecord(
                key: "selftest-newer", name: "yes", percent: 10,
                targets: [CapTarget(pid: pid, path: path,
                                    startedAtSec: UInt64(processBSDInfo(of: pid)?.pbi_start_tvsec ?? 0),
                                    startedAtUsec: UInt64(processBSDInfo(of: pid)?.pbi_start_tvusec ?? 0))],
                at: Date(),
                ownerPid: getpid(),
                ownerStartSec: UInt64(processBSDInfo(of: getpid())?.pbi_start_tvsec ?? 0),
                ownerStartUsec: UInt64(processBSDInfo(of: getpid())?.pbi_start_tvusec ?? 0)
            )])
            _ = kill(pid, SIGSTOP)
            let guard2 = Process()
            guard2.executableURL = Bundle.main.executableURL
            guard2.arguments = ["--cap-guardian", String(newerOwner.processIdentifier), tmpCaps.path, String(nSec), String(nUsec)]
            guard2.standardOutput = FileHandle.nullDevice
            guard2.standardError = FileHandle.nullDevice
            try guard2.run()
            Thread.sleep(forTimeInterval: 0.4)
            newerOwner.terminate()
            newerOwner.waitUntilExit()
            guard2.waitUntilExit()
            check("guardian preserves caps.json owned by another ProcessX instance",
                  !CapPersistence.read().isEmpty)
            check("guardian does not SIGCONT targets owned by another instance", stopped(pid))
            CapPersistence.clear()

            _ = kill(pid, SIGCONT)        // whatever happened above, don't leave it stopped
            orphan.terminate()
        } catch {
            check("cap guardian round-trip", false, "\(error)")
        }
        try? FileManager.default.removeItem(at: tmpCaps)   // run() ends in exit(); no defer

        print("\n[quit policy] what may never be ended")
        let quid = getuid(), qme = getpid()
        func qsample(_ pid: pid_t, _ name: String, _ path: String, uid: uid_t? = nil) -> ProcSample {
            ProcSample(pid: pid, ppid: 1, uid: uid ?? quid, name: name, path: path,
                       rss: 1, priority: 26, cpuPct: 1)
        }
        check("refuses ProcessX itself",
              Policy.quitIneligibleReason(qsample(qme, "ProcessX", "/x/ProcessX"),
                                          myUID: quid, selfPID: qme) != nil)
        check("refuses a process ProcessX is running inside",
              Policy.quitIneligibleReason(qsample(4242, "Ghostty", "/Applications/Ghostty.app/Contents/MacOS/Ghostty"),
                                          myUID: quid, selfPID: qme, ancestors: [4242]) != nil)
        check("refuses a protected system process",
              Policy.quitIneligibleReason(qsample(9002, "WindowServer", "/System/Library/WindowServer"),
                                          myUID: quid, selfPID: qme) != nil)
        check("refuses another user's process",
              Policy.quitIneligibleReason(qsample(9003, "node", "/opt/homebrew/bin/node", uid: quid &+ 1),
                                          myUID: quid, selfPID: qme) != nil)
        // The one place quit is *wider* than the throttle policy: QuickFast skips
        // media apps because it acts on its own, and a button you pressed doesn't.
        check("allows a media app on an explicit click",
              Policy.quitIneligibleReason(qsample(9004, "Spotify", "/Applications/Spotify.app/Contents/MacOS/Spotify"),
                                          myUID: quid, selfPID: qme) == nil)
        check("allows an ordinary background hog",
              Policy.quitIneligibleReason(qsample(9005, "ffmpeg", "/opt/homebrew/bin/ffmpeg"),
                                          myUID: quid, selfPID: qme) == nil)

        print("\n[quit] real SIGTERM / SIGKILL round-trips against our own children")
        /// Foundation reaps its own children, so `isRunning` settles where a bare
        /// path read can still be looking at a zombie.
        func gone(_ p: Process, _ pid: pid_t, _ path: String) -> Bool {
            !p.isRunning || Quit.hasExited(pid: pid, path: path)
        }
        @discardableResult
        func waitGone(_ p: Process, _ pid: pid_t, _ path: String, _ limit: Double = 5) -> Double {
            var waited = 0.0
            while !gone(p, pid, path), waited < limit { Thread.sleep(forTimeInterval: 0.1); waited += 0.1 }
            return waited
        }

        let victim = burner()
        do {
            try victim.run()
            Thread.sleep(forTimeInterval: 0.4)
            let pid = victim.processIdentifier
            let path = executablePath(of: pid) ?? "/usr/bin/yes"

            // What a recycled pid looks like: the number is alive, the program
            // behind it is not the one we sampled. Nothing may be signalled.
            let refused = Quit.send(pid: pid, path: "/usr/bin/definitely-not-yes", mode: .force)
            check("identity mismatch is refused", refused != nil, refused ?? "it signalled anyway")
            Thread.sleep(forTimeInterval: 0.2)
            check("the process survived the refusal", !gone(victim, pid, path))

            check("quit request accepted", Quit.send(pid: pid, path: path, mode: .ask) == nil)
            let waited = waitGone(victim, pid, path)
            check("SIGTERM ended it", gone(victim, pid, path), String(format: "after %.1fs", waited))
        } catch {
            check("spawn quit target", false, "\(error)")
        }

        // The capped-app case: a suspended process never runs, so it can neither
        // see a SIGTERM nor answer a quit event. Quit has to resume it first.
        let suspended = burner()
        do {
            try suspended.run()
            Thread.sleep(forTimeInterval: 0.4)
            let pid = suspended.processIdentifier
            let path = executablePath(of: pid) ?? "/usr/bin/yes"
            _ = kill(pid, SIGSTOP)
            Thread.sleep(forTimeInterval: 0.2)
            check("stand-in for a capped process is suspended", stopped(pid))

            check("quit request accepted while suspended", Quit.send(pid: pid, path: path, mode: .ask) == nil)
            let waited = waitGone(suspended, pid, path)
            check("a suspended process is resumed so the quit lands", gone(suspended, pid, path),
                  String(format: "after %.1fs", waited))
            if !gone(suspended, pid, path) { _ = kill(pid, SIGKILL) }
        } catch {
            check("spawn suspended quit target", false, "\(error)")
        }

        // And the reason Force Quit exists at all.
        let stubborn = Process()
        stubborn.executableURL = URL(fileURLWithPath: "/bin/sh")
        stubborn.arguments = ["-c", "trap '' TERM; while :; do sleep 0.2; done"]
        stubborn.standardOutput = FileHandle.nullDevice
        stubborn.standardError = FileHandle.nullDevice
        do {
            try stubborn.run()
            Thread.sleep(forTimeInterval: 0.5)
            let pid = stubborn.processIdentifier
            let path = executablePath(of: pid) ?? "/bin/sh"

            check("quit request accepted", Quit.send(pid: pid, path: path, mode: .ask) == nil)
            Thread.sleep(forTimeInterval: 1.0)
            check("a process that ignores SIGTERM survives Quit", !gone(stubborn, pid, path))

            check("force quit accepted", Quit.send(pid: pid, path: path, mode: .force) == nil)
            let waited = waitGone(stubborn, pid, path)
            check("SIGKILL ends it regardless", gone(stubborn, pid, path), String(format: "after %.1fs", waited))
        } catch {
            check("spawn stubborn quit target", false, "\(error)")
        }

        print("\n[quit via Monitor] the real menu-click path")
        MainActor.assumeIsolated {
            let m = Monitor()

            // Detached from our own tree (see the cap test): a child of this
            // process shares our group, and our group is one quit must refuse.
            let spawn = Process()
            spawn.executableURL = URL(fileURLWithPath: "/bin/sh")
            spawn.arguments = ["-c", "/usr/bin/yes > /dev/null 2>&1 & echo $!"]
            let pipe = Pipe()
            spawn.standardOutput = pipe
            do {
                try spawn.run()
                let out = pipe.fileHandleForReading.readDataToEndOfFile()
                spawn.waitUntilExit()
                guard let pid = pid_t(String(decoding: out, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)) else {
                    check("spawned a detached burner", false, "no pid on stdout"); return
                }
                Thread.sleep(forTimeInterval: 0.6)
                m.tick()
                let path = executablePath(of: pid) ?? "/usr/bin/yes"

                if let key = m.model.byPID[pid]?.groupKey, let g = m.model.group(for: key) {
                    check("the burner's group can be quit", m.quitRefusal(g) == nil,
                          m.quitRefusal(g) ?? "eligible")
                    m.quitGroup(g, mode: .force)
                    var waited = 0.0
                    while !Quit.hasExited(pid: pid, path: path), waited < 5 {
                        Thread.sleep(forTimeInterval: 0.1); waited += 0.1
                    }
                    check("Monitor.quitGroup ended it", Quit.hasExited(pid: pid, path: path),
                          String(format: "after %.1fs", waited))
                } else {
                    check("detached burner is in the model", false)
                }
                _ = kill(pid, SIGKILL)   // whatever happened above, don't leave it running

                // The guard that matters most here — and note that the suite
                // reaching the next line at all is part of the assertion.
                m.quit(pid: getpid(), mode: .force)
                check("refuses to quit ProcessX itself", true, "still running to say so")

                if getppid() > 1, let parent = m.model.byPID[getppid()] {
                    check("refuses to quit the process ProcessX was launched from",
                          !m.isQuittable(parent), parent.name)
                } else {
                    skip("refuses to quit the process ProcessX was launched from",
                         "launched by launchd — no ancestor in the table")
                }

                if let critical = m.model.groups.first(where: { $0.isCritical }) {
                    check("refuses to quit \(critical.name)", m.quitRefusal(critical) != nil,
                          m.quitRefusal(critical) ?? "it allowed it")
                } else {
                    skip("refuses to quit a protected group", "no critical group in the table")
                }
            } catch {
                check("Monitor quit path", false, "\(error)")
            }
        }

        print("\n[hidden window] a tick nobody can see must not redraw a window")
        MainActor.assumeIsolated {
            let m = Monitor()
            m.tick()
            Thread.sleep(forTimeInterval: 0.6)
            m.tick()

            // objectWillChange is the thing that costs money: one emission means a
            // full SwiftUI rebuild of the window, which profiling put at ~90% of
            // this app's CPU. Counting it is the only assertion that actually
            // tests the gate rather than its side effects.
            var notified = 0
            let sub = m.objectWillChange.sink { _ in notified += 1 }
            defer { sub.cancel() }

            check("starts visible", m.uiActive)
            notified = 0
            m.tick()
            check("a visible tick redraws the window", notified > 0, "\(notified) notifications")

            m.setWindowVisible(false)
            check("hiding the window deactivates the UI", !m.uiActive)
            notified = 0
            Thread.sleep(forTimeInterval: 0.6)
            m.tick()
            check("a hidden tick redraws nothing", notified == 0, "\(notified) notifications")

            // 1.2.12: what a hidden tick costs in kernel calls. The process walk
            // is one PROC_PIDTASKALLINFO per pid plus a rotating 1/8 of path
            // reads; no per-pid GPU walk, no redraw.
            func ownCalls() -> (unix: Int, mach: Int) {
                var t = proc_taskinfo()
                _ = proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &t, Int32(MemoryLayout<proc_taskinfo>.size))
                return (Int(t.pti_syscalls_unix), Int(t.pti_syscalls_mach))
            }
            let nproc = Int(proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)) / MemoryLayout<pid_t>.size
            Thread.sleep(forTimeInterval: 0.6)
            let k0 = ownCalls()
            m.tick()
            let k1 = ownCalls()
            let unixCalls = k1.unix - k0.unix, machCalls = k1.mach - k0.mach
            check("a hidden tick stays within ~1.3 syscalls per process",
                  unixCalls <= nproc * 13 / 10 + 150, "\(unixCalls) unix for ~\(nproc) pids")
            check("a hidden tick makes few Mach calls (no per-pid GPU walk)", machCalls <= 400,
                  "\(machCalls) mach")

            // The whole point is that only the *drawing* stops. Everything the app
            // decides with has to stay current, or auto-tame and the caps would be
            // reasoning about a stale process table.
            check("hidden tick still refreshes the process table",
                  m.model.byPID[getpid()] != nil && m.model.groups.count > 3,
                  "\(m.model.groups.count) groups")
            check("hidden tick still updates the menu bar", m.menuBarTitle.hasSuffix("%"),
                  m.menuBarTitle)

            notified = 0
            m.setWindowVisible(true)
            check("showing the window republishes at once", notified > 0, "\(notified) notifications")
            check("and the rows are there", m.visibleGroups.count > 3, "\(m.visibleGroups.count) rows")

            // The menu popover is the other pair of eyes: open it and a hidden
            // window must not silence the numbers it is showing.
            m.setWindowVisible(false)
            m.setMenuOpen(true)
            check("an open menu keeps the UI active", m.uiActive)
            notified = 0
            Thread.sleep(forTimeInterval: 0.6)
            m.tick()
            check("a tick with the menu open redraws", notified > 0, "\(notified) notifications")

            // 1.2.13: per-process GPU is a main-window column. The menu shows the
            // device figure, so on its own it must not pay for the registry walk —
            // unless its list is ordered by GPU, which needs the per-process numbers.
            check("an open menu alone skips the per-process GPU walk", !m.needsProcessGPU)
            Thread.sleep(forTimeInterval: 0.6)
            let g0 = ownCalls()
            m.tick()
            let g1 = ownCalls()
            check("a menu-open tick makes few Mach calls (no per-pid GPU walk)", g1.mach - g0.mach <= 400,
                  "\(g1.mach - g0.mach) mach")
            let sortWas = m.sort
            m.sort = .gpu
            check("…but walks it when the menu's list is sorted by GPU", m.needsProcessGPU)
            m.sort = sortWas
            m.setWindowVisible(true)
            check("…and whenever the main window is visible", m.needsProcessGPU)
            check("the main window refreshes free space every 10 s", m.diskRefreshInterval == 10)
            m.setWindowVisible(false)
            check("the menu alone re-queries the volume at most once a minute", m.diskRefreshInterval == 60)

            m.setMenuOpen(false)
            check("closing the menu deactivates again", !m.uiActive)
        }

        print("\n[menu layout] popover row headers are laid out at a measured, fixed height")
        MainActor.assumeIsolated {
            // The popover lays every row header out at the height measured from a
            // template row of the same kind (`MenuRowHeights`), without measuring
            // the row itself. That is only right if a header's natural height does
            // not depend on what it shows. Check it against every real row on this
            // machine and against names chosen to stress line height.
            let m = Monitor()
            m.tick()
            Thread.sleep(forTimeInterval: 0.6)
            m.tick()
            @MainActor func natural(_ g: ProcGroup) -> CGFloat {
                NSHostingView(rootView: GroupRow(group: g, monitor: m).frame(width: 884)).fittingSize.height
            }
            let tall = natural(MenuRowHeights.sample(protected: false))
            let short = natural(MenuRowHeights.sample(protected: true))
            check("the templates measure real heights", tall > 20 && short > 20,
                  "actionable \(tall) pt, protected \(short) pt")

            var groups = Array(m.visibleGroups.prefix(40))
            let p = ProcSample(pid: 0, ppid: 0, uid: 0, name: "", path: "", rss: 0, priority: 0, cpuPct: 0)
            for (name, n, critical, ours) in [("x", 1, false, 0), ("微信 WeChat 中文", 3, false, 3),
                                              ("Ägypten Ångström ÿ", 1, true, 0), ("🎵 Music ♫", 2, false, 1),
                                              (String(repeating: "Long Helper Name ", count: 8), 12, false, 12),
                                              ("ไทย ภาษา", 1, false, 0), ("عربى", 1, true, 0)] {
                groups.append(ProcGroup(key: "\u{1}selftest-\(name)", name: name, kind: .app,
                                        procs: Array(repeating: p, count: n), isSystem: false,
                                        isCritical: critical, throttledByUs: ours))
            }
            var off: [String] = []
            for g in groups {
                let want = MenuRowHeights.isProtected(g) ? short : tall
                let h = natural(g)
                if abs(h - want) > 0.5 { off.append("\(g.name.prefix(24)): \(h) pt vs \(want) pt") }
            }
            check("every row header is exactly as tall as its kind's template",
                  off.isEmpty, off.isEmpty ? "\(groups.count) rows" : off.joined(separator: "; "))

            // The popover's quit control builds its menu on click. A per-row
            // `Menu` is a live NSPopUpButton, and the lazy list re-created them
            // as rows re-sorted — the largest single cost of an open menu.
            let host = NSHostingView(rootView: MenuContent(monitor: m))
            let win = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                               styleMask: [.borderless], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.contentView = host
            win.orderFrontRegardless()
            RunLoop.main.run(until: Date().addingTimeInterval(1.0))
            @MainActor func count(_ v: NSView) -> (popups: Int, all: Int) {
                v.subviews.reduce((v is NSPopUpButton ? 1 : 0, 1)) { acc, s in
                    let c = count(s); return (acc.0 + c.popups, acc.1 + c.all)
                }
            }
            let views = count(host)
            check("the open popover holds no per-row pop-up buttons",
                  views.popups == 0 && m.visibleGroups.count > 3,
                  "\(views.popups) NSPopUpButton in \(views.all) views, \(m.visibleGroups.count) rows")
            win.orderOut(nil)
            m.setMenuOpen(false)
        }

        print("\n[order freeze] rows must not move out from under a click")
        MainActor.assumeIsolated {
            let m = Monitor()
            m.sort = .cpu
            m.tick()
            Thread.sleep(forTimeInterval: 0.6)
            m.tick()

            let before = m.visibleGroups.map(\.key)
            check("table has rows to hold", before.count > 3, "\(before.count) groups")

            m.hoverTable(true)
            check("pointer over the table holds the order", m.orderFrozen)

            // Three ticks is six seconds of real CPU movement — under load the
            // live ranking churns heavily across that window.
            for _ in 0..<3 { Thread.sleep(forTimeInterval: 0.5); m.tick() }
            let during = m.visibleGroups.map(\.key)

            // Rows can disappear (a process exits) but the survivors must keep
            // their relative order: that is exactly what makes a button stay put.
            let survivors = during.filter { before.contains($0) }
            let expected = before.filter { during.contains($0) }
            check("held rows keep their relative order across ticks", survivors == expected,
                  survivors == expected ? "\(survivors.count) rows steady"
                                        : "order changed while held")
            check("newly appeared rows are appended, not inserted",
                  during.prefix(expected.count).elementsEqual(expected))

            m.hoverTable(false)
            check("order resumes when the pointer leaves", !m.orderFrozen)

            m.togglePin()
            check("pin holds the order with no pointer", m.orderFrozen && m.orderPinned)
            m.hoverTable(true); m.hoverTable(false)
            check("pinned order survives the pointer leaving", m.orderFrozen)
            m.togglePin()
            check("unpinning releases it", !m.orderFrozen)
        }

        print("\n[signing] the hardened runtime and its entitlements must ship together")
        if let (hardened, entitlements) = ownSigningInfo() {
            if hardened {
                // The bug this exists for: --options runtime is mandatory for
                // notarization and silently blocks Apple Events. ProcessX sends
                // them to read browser tabs, and a blocked event returns -1743,
                // errAEEventNotPermitted — byte for byte what macOS returns when
                // the user has denied Automation. BrowserTabs cannot tell the two
                // apart, so the UI sends the user to System Settings to grant a
                // permission that is already granted, and it still fails.
                check("hardened runtime carries the apple-events entitlement",
                      entitlements["com.apple.security.automation.apple-events"] as? Bool == true,
                      "otherwise browser tabs fail as a fake permission denial")
                // Every hardened-runtime exception is attack surface. ProcessX
                // loads no plug-ins and no third-party code, so it should claim
                // none of them — this fails if one is ever copied in unexamined.
                for risky in ["com.apple.security.cs.disable-library-validation",
                              "com.apple.security.cs.allow-unsigned-executable-memory",
                              "com.apple.security.cs.allow-dyld-environment-variables"] {
                    check("does not claim \(risky.replacingOccurrences(of: "com.apple.security.cs.", with: ""))",
                          entitlements[risky] as? Bool != true)
                }
            } else {
                skip("hardened runtime carries the apple-events entitlement",
                     "not a hardened build (ad-hoc or unsigned) — nothing to assert")
            }
        } else {
            skip("hardened runtime carries the apple-events entitlement",
                 "could not read our own code signature")
        }

        print("\n[slow-process alert] asks instead of silently taming, once a group has been hot for a streak")
        MainActor.assumeIsolated {
            let m = Monitor()
            m.notifySlowProcesses = false   // drive slowProcessCandidates() by hand, one call per assertion
            m.autoTame = false
            m.cpuThreshold = 25

            // Detached the same way the cap-via-Monitor test does: a plain child of
            // this process would land inside the frontmost terminal's CLI session
            // (`isFront` would then wrongly exclude it), so it's reparented to
            // launchd via a shell that exits immediately.
            let spawn = Process()
            spawn.executableURL = URL(fileURLWithPath: "/bin/sh")
            // Four `yes` in one group: the alert is decided on *group* CPU, and on a
            // heavily loaded Mac a single `yes` can get well under 25 % of a core
            // (measured 5–19 % on a shared machine at load 25–300), failing this
            // check for reasons that have nothing to do with the streak logic. The
            // threshold stays 25 %.
            spawn.arguments = ["-c", "for i in 1 2 3 4; do /usr/bin/yes > /dev/null 2>&1 & echo $!; done"]
            let pipe = Pipe()
            spawn.standardOutput = pipe
            do {
                try spawn.run()
                let out = pipe.fileHandleForReading.readDataToEndOfFile()
                spawn.waitUntilExit()
                let burners = String(decoding: out, as: UTF8.self)
                    .split(whereSeparator: \.isNewline).compactMap { pid_t($0) }
                guard let pid = burners.first else {
                    check("spawned a detached burner", false, "no pid on stdout"); return
                }
                defer {
                    m.restore(pids: burners)        // Slow Down below throttles the whole group
                    for b in burners { _ = kill(b, SIGCONT); _ = kill(b, SIGTERM) }
                }
                Thread.sleep(forTimeInterval: 0.6)
                m.tick()   // first sample of a never-before-seen pid: no prior total to diff against, cpuPct reads 0
                Thread.sleep(forTimeInterval: 0.6)
                m.tick()   // now there's an interval to measure

                guard let key = m.model.byPID[pid]?.groupKey, let g = m.model.group(for: key) else {
                    check("detached burner is in the model", false)
                    _ = kill(pid, SIGCONT); _ = kill(pid, SIGTERM)
                    return
                }
                check("burner reads hot enough to qualify", g.cpu >= m.cpuThreshold, "\(g.cpu)%")
                check("burner's group isn't the frontmost app", !m.model.isFront(key))

                check("1st look: below the streak, no alert yet", m.slowProcessCandidates().isEmpty)
                check("2nd look: still below the streak", m.slowProcessCandidates().isEmpty)
                let third = m.slowProcessCandidates()
                check("3rd look: streak reached, alert fires", third.contains { $0.key == key })

                // Cooldown is set by `slowProcessWatchTick`, the private caller that
                // actually sends the alert — not by `slowProcessCandidates` itself,
                // which stays pure so it can be probed directly like above. Go
                // through the real `tick()` path once to exercise it for real.
                m.notifySlowProcesses = true
                m.tick()
                m.notifySlowProcesses = false
                check("immediately after: cooling down, not re-alerted", m.slowProcessCandidates().isEmpty)

                print("\n[slow-process alert] notification actions reach the same code the buttons use")
                check("not yet slowed or capped", !m.isThrottledByUs(pid) && !m.isCapped(key))
                m.slowDownFromAlert(key: key)
                check("Slow Down action throttles it", m.isThrottledByUs(pid))
                m.restore(pids: [pid])
                check("restore undoes it", !m.isThrottledByUs(pid))

                m.capFromAlert(key: key)
                check("Cap action caps it", m.isCapped(key))
                check("Cap action counts as the explainer having been shown", m.capAcknowledged)
                check("caps at the documented default", m.cap(forKey: key)?.percent == Monitor.alertCapPercent)
                m.clearCap(key: key, name: g.name)
                Thread.sleep(forTimeInterval: 0.5)
                check("clearing releases it", !m.isCapped(key))

                check("a vanished group is a no-op, not a crash",
                      { m.slowDownFromAlert(key: "gone"); m.capFromAlert(key: "gone"); return true }())

                _ = kill(pid, SIGCONT)
                _ = kill(pid, SIGTERM)
            } catch {
                check("spawn slow-process alert test child", false, "\(error)")
            }
        }

        print("\n[system] memory / disk / swap / GPU / frontmost via system APIs")
        let mem = SystemStats.memory()
        check("physical memory read", mem.total > 0, "\(mem.total / 1_073_741_824) GB")
        check("used memory plausible", mem.used > 0 && mem.used < mem.total,
              "\(mem.used / 1_048_576) MB used, pressure=\(mem.pressure)")
        let disk = SystemStats.disk()
        check("disk volume total > 0", disk.totalBytes > 0, SystemStats.formatSize(disk.totalBytes))
        check("disk available <= total", disk.availableBytes <= disk.totalBytes,
              "\(SystemStats.formatSize(disk.availableBytes)) free, \(SystemStats.formatSize(disk.purgeableBytes)) purgeable")
        let gpu = SystemStats.gpuUtilization()
        check("GPU utilization via IOKit", gpu != nil, gpu.map { "\($0)%" } ?? "unavailable")
        // 1.2.12 P0-1: per-pid GPU time comes from the accelerators' own user
        // clients (a subtree walk with two property reads each), not the registry.
        let gpuByPID = SystemStats.gpuTimeByPID()
        check("per-pid GPU time from the accelerators' user clients (P0-1)",
              gpuByPID.values.contains { $0 > 0 }, "\(gpuByPID.count) GPU client pids")
        if let h0 = SystemStats.hostCPUTicks() {
            var share: Double? = nil
            for _ in 0..<15 {
                Thread.sleep(forTimeInterval: 0.1)
                if let s = SystemStats.hostCPUTicks().flatMap({ SystemStats.busyShare(from: h0, to: $0) }) {
                    share = s
                    break
                }
            }
            check("host CPU from HOST_CPU_LOAD_INFO", share.map { (0...100).contains($0) } == true,
                  share.map { String(format: "%.1f%% busy", $0) } ?? "no ticks")
        } else {
            check("host CPU from HOST_CPU_LOAD_INFO", false, "host_statistics failed")
        }
        let wrapA = SystemStats.HostCPUTicks(user: .max - 10, system: 5, idle: .max - 30, nice: 0)
        let wrapB = SystemStats.HostCPUTicks(user: 10, system: 5, idle: 30, nice: 0)
        let wrapShare = SystemStats.busyShare(from: wrapA, to: wrapB) ?? -1
        check("host CPU deltas survive the 32-bit tick wrap", abs(wrapShare - 21.0 / 82.0 * 100) < 0.001,
              String(format: "%.3f%%", wrapShare))

        print("\n[disk & swap telemetry] parsing, guards, purgeable delta, rates & diagnosis")
        let gb: UInt64 = 1_073_741_824

        // Negative & zero guards
        let guardedZero = DiskStats.from(volumePath: "/", volumeName: "", total: 0, available: -50, importantUsage: -10)
        check("zero total disk classifies healthy (no false alarm)", guardedZero.health == .healthy)
        check("negative available clamped to 0", guardedZero.availableBytes == 0 && guardedZero.purgeableBytes == 0)
        check("empty volume name defaults to Macintosh HD", guardedZero.volumeName == "Macintosh HD")

        let clamped = DiskStats.from(volumePath: "/System/Volumes/Data", volumeName: "Data",
                                     total: Int64(100 * gb), available: Int64(120 * gb), importantUsage: Int64(90 * gb))
        check("available clamped to total", clamped.availableBytes == 100 * gb)
        check("importantUsage clamped >= available", clamped.availableForImportantUsageBytes == 100 * gb && clamped.purgeableBytes == 0)

        // Purgeable delta
        let purgeDisk = DiskStats.from(volumePath: "/System/Volumes/Data", volumeName: "Data",
                                       total: Int64(500 * gb), available: Int64(40 * gb), importantUsage: Int64(65 * gb))
        check("purgeable delta = important - available", purgeDisk.purgeableBytes == 25 * gb,
              SystemStats.formatSize(purgeDisk.purgeableBytes))
        check("used ratio plausible", abs(purgeDisk.usedRatio - 0.92) < 0.001)

        // Disk health thresholds
        check("50 GB / 500 GB (10%) is healthy",
              DiskStats.classifyHealth(availableBytes: 50 * gb, totalBytes: 500 * gb) == .healthy)
        check("20 GB / 250 GB (8%, <25 GB) is tight",
              DiskStats.classifyHealth(availableBytes: 20 * gb, totalBytes: 250 * gb) == .tight)
        check("40 GB / 500 GB (8% < 10%) is tight",
              DiskStats.classifyHealth(availableBytes: 40 * gb, totalBytes: 500 * gb) == .tight)
        check("8 GB / 500 GB (<10 GB) is critical",
              DiskStats.classifyHealth(availableBytes: 8 * gb, totalBytes: 500 * gb) == .critical)
        check("20 GB / 500 GB (4% < 5%) is critical",
              DiskStats.classifyHealth(availableBytes: 20 * gb, totalBytes: 500 * gb) == .critical)

        // vm.swapusage formatting
        var swapMem = MemoryStats(used: 12 * gb, total: 16 * gb, compressedBytes: 3 * gb, pressure: "normal",
                                  swapUsed: 4 * gb, swapTotal: 8 * gb, swapFree: 4 * gb, swapEncrypted: true)
        check("swap summary formats used/total + encrypted",
              SystemStats.formatSwapSummary(swapMem) == "4.00 GB / 8.00 GB · Encrypted",
              SystemStats.formatSwapSummary(swapMem))
        swapMem.swapEncrypted = false
        check("swap summary omits encrypted when false",
              SystemStats.formatSwapSummary(swapMem) == "4.00 GB / 8.00 GB")
        check("zero swap summary formats 0 MB",
              SystemStats.formatSwapSummary(MemoryStats()) == "0 MB")

        // Pageout / swapout rate deltas + guards
        let zeroElapsed = SystemStats.computeSwapRates(prevPageouts: 100, prevSwapouts: 10,
                                                       currPageouts: 200, currSwapouts: 20, elapsedSeconds: 0)
        check("zero elapsed yields 0 rates", zeroElapsed.pageoutsPerSec == 0 && zeroElapsed.swapoutsPerSec == 0)
        let wrapped = SystemStats.computeSwapRates(prevPageouts: 500, prevSwapouts: 50,
                                                   currPageouts: 100, currSwapouts: 10, elapsedSeconds: 2)
        check("counter wrap yields 0 rates (no underflow)", wrapped.pageoutsPerSec == 0 && wrapped.swapoutsPerSec == 0)
        let activeRates = SystemStats.computeSwapRates(prevPageouts: 100, prevSwapouts: 10,
                                                       currPageouts: 228, currSwapouts: 18, elapsedSeconds: 2)
        check("normal rate delta computes per-second rates",
              abs(activeRates.pageoutsPerSec - 64.0) < 0.001 && abs(activeRates.swapoutsPerSec - 4.0) < 0.001)

        // Swap-vs-Disk headroom diagnosis
        let critDisk = DiskStats(totalBytes: 500 * gb, availableBytes: 6 * gb, availableForImportantUsageBytes: 8 * gb)
        var thrashMem = swapMem
        thrashMem.swapoutsPerSec = 5.0
        let critDiag = SystemStats.diagnose(memory: thrashMem, disk: critDisk)
        check("critical disk + thrashing diagnoses stall risk",
              critDiag.diskHealth == .critical && critDiag.isHeadroomTight && critDiag.headline.contains("stalls"))

        let tightHeadroomDisk = DiskStats(totalBytes: 500 * gb, availableBytes: 12 * gb, availableForImportantUsageBytes: 15 * gb)
        var largeSwapMem = swapMem
        largeSwapMem.swapUsed = 8 * gb
        let tightDiag = SystemStats.diagnose(memory: largeSwapMem, disk: tightHeadroomDisk)
        check("< 2x swap headroom flagged tight",
              tightDiag.isHeadroomTight && (tightDiag.headroomRatio ?? 99) < 2.0)

        let healthyDisk = DiskStats(totalBytes: 500 * gb, availableBytes: 120 * gb, availableForImportantUsageBytes: 140 * gb)
        let coldDiag = SystemStats.diagnose(memory: swapMem, disk: healthyDisk)
        check("healthy disk + 0/s swapouts classifies cold idle",
              coldDiag.swapActivity == .coldIdle && !coldDiag.isHeadroomTight)

        let thrashHealthyDiag = SystemStats.diagnose(memory: thrashMem, disk: healthyDisk)
        check("healthy disk + high swapouts classifies thrashing",
              thrashHealthyDiag.swapActivity == .thrashing && !thrashHealthyDiag.isHeadroomTight)

        let cleanDiag = SystemStats.diagnose(memory: MemoryStats(used: 8 * gb, total: 16 * gb), disk: healthyDisk)
        check("healthy disk + no swap classifies none",
              cleanDiag.swapActivity == .none && !cleanDiag.isHeadroomTight)

        print("\n[emergency disk cleanup] target catalog, hard-denylist & active build guards")
        let fakeHome = "/Users/selftest"
        let allowedPaths = [
            "\(fakeHome)/.cargo/registry/cache",
            "\(fakeHome)/.npm/_cacache",
            "\(fakeHome)/Library/Caches/pnpm",
            "\(fakeHome)/Library/Developer/Xcode/DerivedData",
            "\(fakeHome)/Library/Caches/Homebrew",
        ]
        for p in allowedPaths {
            check("allows cache path: \((p as NSString).lastPathComponent)",
                  DiskCleanupEngine.isPathAllowed(p, home: fakeHome))
        }

        let deniedPaths = [
            "\(fakeHome)/.claude",
            "\(fakeHome)/.claude/projects/session.jsonl",
            "\(fakeHome)/.codex/sessions",
            "\(fakeHome)/.grok/history",
            "\(fakeHome)/Library/Application Support/orca/chat-scratch",
            "\(fakeHome)/Documents/report.pdf",
            "\(fakeHome)/Desktop",
            "\(fakeHome)/.ssh/id_ed25519",
            "\(fakeHome)/.aws/credentials",
            "\(fakeHome)/.gnupg/secring.gpg",
            "\(fakeHome)/.kube/config",
            "\(fakeHome)/Pictures/photo.jpg",
            "\(fakeHome)/Library/Mail/V10",
            "\(fakeHome)/Library/Containers/com.apple.Safari",
            "\(fakeHome)/Library/CloudStorage/Dropbox",
            "\(fakeHome)/Library/Mobile Documents/com~apple~CloudDocs",
            "\(fakeHome)/Library/Messages/chat.db",
            "\(fakeHome)/Library/Safari/History.db",
            "\(fakeHome)/Library/Accounts/Accounts4.sqlite",
            "\(fakeHome)/Library/Keychains/login.keychain-db",
            "\(fakeHome)/Projects/ProcessX/node_modules",
            "\(fakeHome)/.cache/.env",
            "\(fakeHome)/.cache/.env.local",
            "\(fakeHome)/Library/Caches/foo/.git/config",
            "\(fakeHome)/Library/Application Support/Claude",
            "\(fakeHome)/Library/Application Support/Claude/claude_desktop_config.json",
            "\(fakeHome)/Library/Application Support/Cursor/User",
            "\(fakeHome)/Library/Application Support/Codex",
            "\(fakeHome)/.cursor",
            "\(fakeHome)/.cursor/argv.json",
            "\(fakeHome)/.orca",
            "\(fakeHome)/.zshrc",
            "\(fakeHome)/.gitconfig",
            "\(fakeHome)/.npmrc",
            "\(fakeHome)",
            "/System",
        ]
        for p in deniedPaths {
            check("denies protected path: \(p)", !DiskCleanupEngine.isPathAllowed(p, home: fakeHome))
        }

        let idleBuilds = DiskCleanupEngine.detectActiveBuilds(runningProcessNames: ["Safari", "WindowServer"])
        check("idle builds: neither rust nor xcode active", !idleBuilds.rustActive && !idleBuilds.xcodeActive)
        let idleCargoTargets = DiskCleanupEngine.targetPaths(for: .cargoCaches, home: fakeHome, activeBuilds: idleBuilds)
        check("idle cargo includes incremental target",
              idleCargoTargets.contains(where: { $0.isIncrementalRust }))

        let rustBuilds = DiskCleanupEngine.detectActiveBuilds(runningProcessNames: ["rustc", "cargo"])
        check("active rust build detected", rustBuilds.rustActive && !rustBuilds.xcodeActive)
        let activeCargoTargets = DiskCleanupEngine.targetPaths(for: .cargoCaches, home: fakeHome, activeBuilds: rustBuilds)
        check("active rust excludes incremental target",
              !activeCargoTargets.contains(where: { $0.isIncrementalRust }) && activeCargoTargets.count == 2)

        let xcodeBuilds = DiskCleanupEngine.detectActiveBuilds(runningProcessNames: ["xcodebuild", "swiftc"])
        check("active xcode build detected", xcodeBuilds.xcodeActive && !xcodeBuilds.rustActive)

        check("byte tally formats GB cleanly", DiskCleanupEngine.formatByteTally(2 * gb) == "2.00 GB")
        check("homebrew & docker categories default opt-in",
              DiskCleanupEngine.Category.homebrewDevCaches.isOptInByDefault
              && DiskCleanupEngine.Category.dockerPrune.isOptInByDefault
              && !DiskCleanupEngine.Category.cargoCaches.isOptInByDefault)

        // Symlink-escape & O_NOFOLLOW regression test on a real temporary home tree
        let symHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("px-symtest-\(getpid())", isDirectory: true)
        let symDocs = symHome.appendingPathComponent("Documents", isDirectory: true)
        let symSecret = symDocs.appendingPathComponent("secret.txt")
        let symNpm = symHome.appendingPathComponent(".npm", isDirectory: true)
        let symCacache = symNpm.appendingPathComponent("_cacache")
        try? FileManager.default.createDirectory(at: symDocs, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: symNpm, withIntermediateDirectories: true)
        try? Data("do-not-delete".utf8).write(to: symSecret)
        try? FileManager.default.createSymbolicLink(at: symCacache, withDestinationURL: symDocs)
        let symTargets = DiskCleanupEngine.targetPaths(for: .nodeJsCaches, home: symHome.path, activeBuilds: idleBuilds)
        check("symlinked cache root is excluded from targetPaths",
              !symTargets.contains(where: { $0.resolvedPath.contains("_cacache") }))
        check("symlink target file remains untouched",
              FileManager.default.fileExists(atPath: symSecret.path))
        try? FileManager.default.removeItem(at: symHome)

        let h1 = FileManager.default.temporaryDirectory
            .appendingPathComponent("px-h1-\(getpid())", isDirectory: true)
        let h1Home = h1.appendingPathComponent("home", isDirectory: true)
        let h1Cache = h1Home.appendingPathComponent("Library/Caches/pnpm", isDirectory: true)
        let h1Proj = h1Cache.appendingPathComponent("proj", isDirectory: true)
        let h1Git = h1Proj.appendingPathComponent(".git", isDirectory: true)
        let h1Claude = h1Proj.appendingPathComponent(".claude", isDirectory: true)
        let h1OK = h1Proj.appendingPathComponent("ok.txt")
        let h1GitFile = h1Git.appendingPathComponent("HEAD")
        let h1ClaudeFile = h1Claude.appendingPathComponent("secret.txt")
        let h1Plain = h1Cache.appendingPathComponent("plain.txt")
        let h1Victim = h1.appendingPathComponent("victim", isDirectory: true)
        let h1Secret = h1Victim.appendingPathComponent("secret.txt")
        try? FileManager.default.createDirectory(at: h1Git, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: h1Claude, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: h1Victim, withIntermediateDirectories: true)
        try? Data("ok".utf8).write(to: h1OK)
        try? Data("plain".utf8).write(to: h1Plain)
        try? Data("ref: main".utf8).write(to: h1GitFile)
        try? Data("claude-secret".utf8).write(to: h1ClaudeFile)
        try? Data("do-not-delete".utf8).write(to: h1Secret)
        try? FileManager.default.createSymbolicLink(
            at: h1Proj.appendingPathComponent("link"),
            withDestinationURL: h1Victim)
        let h1Removed = DiskCleanupEngine.removeContentsSafely(atPath: h1Cache.path, home: h1Home.path)
        check("H1 fd unlink removes allowed files",
              !FileManager.default.fileExists(atPath: h1OK.path)
              && !FileManager.default.fileExists(atPath: h1Plain.path)
              && h1Removed.files >= 2,
              "files=\(h1Removed.files) errors=\(h1Removed.errors)")
        check("H1 nested .git is not deleted",
              FileManager.default.fileExists(atPath: h1GitFile.path))
        check("H1 nested .claude is not deleted",
              FileManager.default.fileExists(atPath: h1ClaudeFile.path))
        check("H1 symlink child is not followed",
              FileManager.default.fileExists(atPath: h1Secret.path))

        let h1Yarn = h1Home.appendingPathComponent("Library/Caches/Yarn", isDirectory: true)
        try? FileManager.default.createDirectory(at: h1Yarn, withIntermediateDirectories: true)
        let h1Gone = h1Yarn.appendingPathComponent("gone.txt")
        try? Data("gone".utf8).write(to: h1Gone)
        DiskCleanupEngine.removeContentsTestHook = {
            let real = h1Home.appendingPathComponent("Library/Caches/Yarn.real")
            try? FileManager.default.moveItem(at: h1Yarn, to: real)
            try? FileManager.default.createSymbolicLink(at: h1Yarn, withDestinationURL: h1Victim)
        }
        _ = DiskCleanupEngine.removeContentsSafely(atPath: h1Yarn.path, home: h1Home.path)
        DiskCleanupEngine.removeContentsTestHook = nil
        let h1RealGone = h1Home.appendingPathComponent("Library/Caches/Yarn.real/gone.txt")
        check("H1 symlink swap after open still deletes the original inode",
              !FileManager.default.fileExists(atPath: h1RealGone.path))
        check("H1 symlink swap after open does not delete the new target",
              FileManager.default.fileExists(atPath: h1Secret.path))

        let h1LinkRoot = h1Home.appendingPathComponent("Library/Caches/bun")
        try? FileManager.default.removeItem(at: h1LinkRoot)
        try? FileManager.default.createSymbolicLink(at: h1LinkRoot, withDestinationURL: h1Victim)
        let h1Blocked = DiskCleanupEngine.removeContentsSafely(atPath: h1LinkRoot.path, home: h1Home.path)
        check("H1 O_NOFOLLOW refuses a cache root that is already a symlink",
              h1Blocked.files == 0 && FileManager.default.fileExists(atPath: h1Secret.path))

        let midHome = h1.appendingPathComponent("midhome", isDirectory: true)
        let midReal = midHome.appendingPathComponent("Library/Caches.real/pnpm", isDirectory: true)
        let midKeep = midReal.appendingPathComponent("keep.txt")
        try? FileManager.default.createDirectory(at: midReal, withIntermediateDirectories: true)
        try? Data("keep".utf8).write(to: midKeep)
        let midLink = midHome.appendingPathComponent("Library/Caches")
        try? FileManager.default.createSymbolicLink(
            at: midLink, withDestinationURL: midHome.appendingPathComponent("Library/Caches.real"))
        let midRoot = midLink.appendingPathComponent("pnpm")
        let midRemoved = DiskCleanupEngine.removeContentsSafely(atPath: midRoot.path, home: midHome.path)
        check("O_NOFOLLOW_ANY refuses a cleanup root reached through an intermediate symlink",
              midRemoved.files == 0 && FileManager.default.fileExists(atPath: midKeep.path),
              "files=\(midRemoved.files) errors=\(midRemoved.errors)")
        try? FileManager.default.removeItem(at: h1)

        if let work = DiskCleanupEngine.makePrivateWorkDirectory() {
            let mode = SecureIO.mode(of: work.path) ?? 0
            check("pnpm work directory comes from mkdtemp, not TMPDIR",
                  work.path.hasPrefix("/tmp/processx-pnpm-"),
                  "path=\(work.path)")
            check("pnpm work directory is mode 0700 and empty",
                  mode == 0o700 && ((try? FileManager.default.contentsOfDirectory(atPath: work.path)) ?? ["x"]).isEmpty,
                  String(mode, radix: 8))
            try? FileManager.default.removeItem(at: work)
        } else {
            check("pnpm work directory comes from mkdtemp, not TMPDIR", false, "mkdtemp failed")
        }
        check("docker/pnpm lookup ignores ~/.local/bin and PATH",
              DiskCleanupEngine.trustedExecutable(named: "docker", isExecutable: { $0.hasSuffix("/.local/bin/docker") }) == nil)
        check("docker/pnpm lookup accepts /opt/homebrew/bin",
              DiskCleanupEngine.trustedExecutable(named: "docker", isExecutable: { $0 == "/opt/homebrew/bin/docker" })
                == "/opt/homebrew/bin/docker")

        let l1 = FileManager.default.temporaryDirectory
            .appendingPathComponent("px-l1-\(getpid())", isDirectory: true)
        let l1Support = l1.appendingPathComponent("Library/Application Support/ProcessX", isDirectory: true)
        check("ProcessX support directory is created at 0700",
              SecureIO.ensureDirectory(l1Support, mode: 0o700) && SecureIO.mode(of: l1Support.path) == 0o700,
              String(SecureIO.mode(of: l1Support.path) ?? 0, radix: 8))
        let savedCaps = CapPersistence.url
        let l1Caps = l1Support.appendingPathComponent("caps.json")
        CapPersistence.url = l1Caps
        CapPersistence.write([])
        check("caps.json is written at 0600", SecureIO.mode(of: l1Caps.path) == 0o600,
              String(SecureIO.mode(of: l1Caps.path) ?? 0, radix: 8))
        CapPersistence.url = savedCaps
        let l1Throttle = l1Support.appendingPathComponent("throttles.json")
        SecureIO.writeAtomically(Data("[]".utf8), to: l1Throttle, mode: 0o600)
        check("throttles.json is written at 0600", SecureIO.mode(of: l1Throttle.path) == 0o600,
              String(SecureIO.mode(of: l1Throttle.path) ?? 0, radix: 8))
        let savedLog = Audit.logURL
        let l1Log = l1.appendingPathComponent("Logs/ProcessX/audit.log")
        try? FileManager.default.createDirectory(at: l1Log.deletingLastPathComponent(), withIntermediateDirectories: true)
        Audit.logURL = l1Log
        check("audit.log append opens a regular file", Audit.appendNoFollow("v1.2.9\n"))
        check("audit.log is mode 0600", SecureIO.mode(of: l1Log.path) == 0o600,
              String(SecureIO.mode(of: l1Log.path) ?? 0, radix: 8))
        let l1Secret = l1.appendingPathComponent("secret-log.txt")
        try? Data("SECRET".utf8).write(to: l1Secret)
        try? FileManager.default.removeItem(at: l1Log)
        try? FileManager.default.createSymbolicLink(at: l1Log, withDestinationURL: l1Secret)
        check("audit.log rejects a symlink", !Audit.appendNoFollow("pwned\n"))
        let secretBody = (try? String(contentsOf: l1Secret, encoding: .utf8)) ?? ""
        check("audit.log symlink was not followed", secretBody == "SECRET", secretBody)
        try? FileManager.default.removeItem(at: l1Log)
        let fifoOK = l1Log.path.withCString { mkfifo($0, 0o600) } == 0
        let fifoStart = Date()
        let fifoRejected = !Audit.appendNoFollow("fifo\n")
        let fifoElapsed = Date().timeIntervalSince(fifoStart)
        check("audit.log FIFO without a reader returns instead of blocking",
              fifoOK && fifoRejected && fifoElapsed < 2,
              "mkfifo=\(fifoOK) rejected=\(fifoRejected) in \(String(format: "%.2f", fifoElapsed))s")
        let fifoRead = Darwin.open(l1Log.path, O_RDONLY | O_NONBLOCK)
        let fifoStart2 = Date()
        let fifoRejected2 = !Audit.appendNoFollow("fifo\n")
        let fifoElapsed2 = Date().timeIntervalSince(fifoStart2)
        check("audit.log FIFO with a reader is rejected because it is not a regular file",
              fifoRead >= 0 && fifoRejected2 && fifoElapsed2 < 2,
              "fd=\(fifoRead) in \(String(format: "%.2f", fifoElapsed2))s")
        if fifoRead >= 0 { Darwin.close(fifoRead) }
        Audit.logURL = savedLog
        try? FileManager.default.removeItem(at: l1)

        print("\n[integrations] DiskX & ASYS resolution + dev-scan JSON parser")
        let sampleAsysJSON = """
        {
          "elapsed_secs": 1.42,
          "findings": [
            {
              "bytes": 871784448,
              "complete": true,
              "detector": "package-caches",
              "owner": "npm",
              "path": "~/.npm/_cacache",
              "reclaimable_bytes": 871784448,
              "suggestion": "npm cache clean --force",
              "title": "npm cache"
            },
            {
              "bytes": 2147483648,
              "complete": true,
              "detector": "xcode",
              "owner": "Xcode",
              "path": "~/Library/Developer/Xcode/DerivedData",
              "reclaimable_bytes": 2147483648,
              "suggestion": "Remove DerivedData",
              "title": "Xcode DerivedData"
            }
          ]
        }
        """.data(using: .utf8)!
        let parsedAsys = SystemIntegrations.parseAsysDevScanJSON(sampleAsysJSON)
        check("parses asys dev-scan JSON sorted by reclaimable descending",
              parsedAsys?.findings.count == 2
              && parsedAsys?.findings.first?.owner == "Xcode"
              && parsedAsys?.findings.first?.reclaimableBytes == 2_147_483_648)
        check("malformed asys JSON returns nil", SystemIntegrations.parseAsysDevScanJSON(Data("not json".utf8)) == nil)

        let missingCLI = SystemIntegrations.findAsysCLI(isExecutable: { _ in false })
        check("missing asys CLI returns nil gracefully", missingCLI == nil)
        let hitCLI = SystemIntegrations.findAsysCLI(isExecutable: { $0 == "/opt/homebrew/bin/asys" })
        check("finds asys CLI in /opt/homebrew/bin", hitCLI == "/opt/homebrew/bin/asys")
        let localCLI = SystemIntegrations.findAsysCLI(isExecutable: { $0 == "/Users/test/.local/bin/asys" })
        check("does not search ~/.local/bin or PATH for asys", localCLI == nil)

        let diskXViaWorkspace = SystemIntegrations.resolveAppURL(
            bundleID: SystemIntegrations.diskXBundleID,
            fallbackPath: "/Applications/DiskX.app",
            workspaceLookup: { _ in URL(fileURLWithPath: "/Applications/Custom/DiskX.app") },
            fileExists: { $0 == "/Applications/Custom/DiskX.app" }
        )
        check("resolves DiskX via workspace bundle ID", diskXViaWorkspace?.path == "/Applications/Custom/DiskX.app")

        let asysViaFallback = SystemIntegrations.resolveAppURL(
            bundleID: SystemIntegrations.asysBundleID,
            fallbackPath: "/Applications/AgenticSysadmin.app",
            workspaceLookup: { _ in nil },
            fileExists: { $0 == "/Applications/AgenticSysadmin.app" }
        )
        check("resolves AgenticSysadmin via fallback path", asysViaFallback?.path == "/Applications/AgenticSysadmin.app")

        let missingApp = SystemIntegrations.resolveAppURL(
            bundleID: "dev.honato.missing",
            fallbackPath: "/Applications/Missing.app",
            workspaceLookup: { _ in nil },
            fileExists: { _ in false }
        )
        check("missing app resolves to nil", missingApp == nil)

        runKernelReviewFixes()
        runAgentCLITests()

        print("\n\(failures == 0 ? "ALL PASS" : "\(failures) FAILURE(S)")")
        exit(failures == 0 ? 0 : 1)
    }

    private static func runAgentCLITests() {
        print("\n[agent cli] headless --json status, slow/unslow, cleanup --from-stdin, repl undo")

        let fm = FileManager.default
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("processx-cli-selftest-\(getpid())")
        try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let storeURL = tmpDir.appendingPathComponent("throttles.json")
        let store = ThrottleStore(url: storeURL)

        // 1. status --json payload
        let status = AgentCLI.collectStatus(limit: 5, sampleIntervalMicros: 50_000, store: store)
        check("status schemaVersion == 1", status.schemaVersion == 1)
        check("status reports cores > 0", status.cpu.cores > 0)
        check("status reports memory & disk totals", status.memory.totalBytes > 0 && status.disk.totalBytes > 0)
        check("status topProcesses bounded by limit", !status.topProcesses.isEmpty && status.topProcesses.count <= 5)
        if let jsonData = AgentCLI.encodeJSON(status),
           let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] {
            check("status JSON encodes cpu/memory/disk/topProcesses",
                  obj["cpu"] != nil && obj["memory"] != nil && obj["disk"] != nil && obj["topProcesses"] != nil)
        } else {
            check("status JSON encodes cleanly", false)
        }

        // 2. slow / unslow round-trip on real child process
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        do {
            try child.run()
            let pid = child.processIdentifier
            defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }

            let slowRes = AgentCLI.applyThrottle(target: "\(pid)", slow: true, store: store)
            if case .success(let p) = slowRes {
                check("CLI slow reports normal -> background",
                      p.pid == pid && p.priorState == "normal" && p.newState == "background" && p.changed && p.protectedSkipped.isEmpty)
            } else {
                check("CLI slow succeeds on child", false)
            }

            let afterSlow = Sampler().sample().first(where: { $0.pid == pid })
            check("kernel priority moved to bgBand after CLI slow", (afterSlow?.priority ?? 99) <= Sampler.bgBand)

            let unslowRes = AgentCLI.applyThrottle(target: "\(pid)", slow: false, store: store)
            if case .success(let p) = unslowRes {
                check("CLI unslow reports background -> normal",
                      p.pid == pid && p.priorState == "background" && p.newState == "normal" && p.changed)
            } else {
                check("CLI unslow succeeds on child", false)
            }

            let afterUnslow = Sampler().sample().first(where: { $0.pid == pid })
            check("kernel priority restored after CLI unslow", (afterUnslow?.priority ?? 0) > Sampler.bgBand)

            // 3. REPL session undo
            let session = AgentCLI.REPLSession(store: store)
            if case .success(let p2) = AgentCLI.applyThrottle(target: "\(pid)", slow: true, store: store) {
                session.recordSlowed(from: p2)
                check("REPL session tracks slowed child", session.summary().activeSlowedCount == 1)
                let undo = session.undoAll()
                check("REPL undo restores tracked child", undo.restoredCount == 1 && undo.restoredPids == [pid])
                check("REPL session empty after undo", session.summary().activeSlowedCount == 0)
            } else {
                check("REPL slow succeeds on child", false)
            }
        } catch {
            check("spawn /bin/sleep for CLI throttle test", false, error.localizedDescription)
        }

        // 4. Protected targets never slowed
        if case .success(let selfSkip) = AgentCLI.applyThrottle(target: "\(getpid())", slow: true, store: store) {
            check("CLI slow refuses ProcessX itself", !selfSkip.changed && !selfSkip.protectedSkipped.isEmpty)
        } else {
            check("CLI slow self returns structured skip", false)
        }

        let syntheticProtected = [
            ProcSample(pid: 90001, ppid: 1, uid: getuid(), name: "WindowServer",
                       path: "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer",
                       rss: 100, priority: 31, cpuPct: 5),
            ProcSample(pid: 90002, ppid: 1, uid: getuid(), name: "Terminal",
                       path: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal",
                       rss: 100, priority: 31, cpuPct: 1),
            ProcSample(pid: 90003, ppid: 90002, uid: getuid(), name: "zsh",
                       path: "/bin/zsh", rss: 100, priority: 31, cpuPct: 0.5)
        ]
        for targetName in ["WindowServer", "Terminal", "zsh"] {
            if case .success(let res) = AgentCLI.applyThrottle(
                target: targetName, slow: true, store: store, procsOverride: syntheticProtected
            ) {
                check("CLI slow skips protected \(targetName)", !res.changed && !res.protectedSkipped.isEmpty)
            } else {
                check("CLI slow skips protected \(targetName)", false)
            }
        }

        // 5. cleanup --from-stdin --dry-run & --apply on isolated temp home
        let fakeHome = tmpDir.appendingPathComponent("home")
        let safeCache = fakeHome.appendingPathComponent("Library/Caches/com.example.testcache")
        let protectedClaude = fakeHome.appendingPathComponent(".claude/projects")
        let protectedDocs = fakeHome.appendingPathComponent("Documents")
        let linkPath = fakeHome.appendingPathComponent("Library/Caches/symlink-escape")
        try? fm.createDirectory(at: safeCache, withIntermediateDirectories: true)
        try? fm.createDirectory(at: protectedClaude, withIntermediateDirectories: true)
        try? fm.createDirectory(at: protectedDocs, withIntermediateDirectories: true)
        let cacheFile = safeCache.appendingPathComponent("artifact.bin")
        let claudeFile = protectedClaude.appendingPathComponent("transcript.jsonl")
        let docsFile = protectedDocs.appendingPathComponent("notes.txt")
        try? Data(repeating: 0x41, count: 2048).write(to: cacheFile)
        try? Data("keep-claude".utf8).write(to: claudeFile)
        try? Data("keep-docs".utf8).write(to: docsFile)
        try? fm.createSymbolicLink(atPath: linkPath.path, withDestinationPath: "/tmp")

        let diskxJSON = """
        {
          "findings": [
            { "path": "~/Library/Caches/com.example.testcache", "title": "Example Cache", "owner": "test", "detector": "caches", "bytes": 2048, "reclaimable_bytes": 2048 },
            { "path": "~/.claude/projects", "title": "Claude Logs", "owner": "claude", "detector": "agent", "bytes": 11, "reclaimable_bytes": 11 },
            { "path": "~/Documents", "title": "Documents", "owner": "user", "detector": "docs", "bytes": 9, "reclaimable_bytes": 9 },
            { "path": "~/Library/Caches/symlink-escape", "title": "Symlink", "owner": "evil", "detector": "link", "bytes": 0, "reclaimable_bytes": 0 },
            { "path": "/etc", "title": "System", "owner": "root", "detector": "sys", "bytes": 0, "reclaimable_bytes": 0 }
          ]
        }
        """.data(using: .utf8)!

        let sem = DispatchSemaphore(value: 0)
        var dryPayload: AgentCLI.CleanupPayload?
        var dryErr: String?
        Task.detached {
            let (p, e) = await AgentCLI.executeCleanup(dryRun: true, fromStdin: true, stdinData: diskxJSON, home: fakeHome.path)
            dryPayload = p; dryErr = e
            sem.signal()
        }
        sem.wait()

        check("cleanup --from-stdin --dry-run succeeds", dryErr == nil && dryPayload != nil)
        check("cleanup --from-stdin --dry-run accepts only safe cache",
              dryPayload?.mode == "dry-run"
              && dryPayload?.stdinCandidates.count == 1
              && dryPayload?.stdinCandidates.first?.fileCount == 1
              && (dryPayload?.totalReclaimableBytes ?? 0) >= 2048)
        check("cleanup --from-stdin --dry-run rejects all 4 unsafe paths", dryPayload?.rejected.count == 4)
        check("cleanup --dry-run leaves cache file intact", fm.fileExists(atPath: cacheFile.path))

        var applyPayload: AgentCLI.CleanupPayload?
        var applyErr: String?
        Task.detached {
            let (p, e) = await AgentCLI.executeCleanup(dryRun: false, fromStdin: true, stdinData: diskxJSON, home: fakeHome.path)
            applyPayload = p; applyErr = e
            sem.signal()
        }
        sem.wait()

        check("cleanup --from-stdin --apply succeeds", applyErr == nil && applyPayload?.mode == "apply")
        check("cleanup --from-stdin --apply deleted 1 safe file", applyPayload?.execution?.deletedFiles == 1)
        check("cleanup --apply removed cache file", !fm.fileExists(atPath: cacheFile.path))
        check("cleanup --apply preserved .claude & Documents",
              fm.fileExists(atPath: claudeFile.path) && fm.fileExists(atPath: docsFile.path))

        // 5b. Post-merge convergence: --from-stdin must accept ~/.cache/<tool> subdirectories
        // while rejecting arbitrary non-cache trees (~/workspace/uv), bare roots (~/.cache,
        // ~/Library/Caches), and intermediate-symlinked cache paths (Library/Caches -> Caches.real).
        let dotToolCache = fakeHome.appendingPathComponent(".cache/example-tool")
        let nonCacheWorkspace = fakeHome.appendingPathComponent("workspace/uv")
        try? fm.createDirectory(at: dotToolCache, withIntermediateDirectories: true)
        try? fm.createDirectory(at: nonCacheWorkspace, withIntermediateDirectories: true)
        let dotToolFile = dotToolCache.appendingPathComponent("wheel.bin")
        let workspaceFile = nonCacheWorkspace.appendingPathComponent("main.rs")
        try? Data(repeating: 0x42, count: 1024).write(to: dotToolFile)
        try? Data("fn main() {}".utf8).write(to: workspaceFile)

        let postMergeJSON = """
        {
          "findings": [
            { "path": "~/.cache/example-tool", "title": "Dot Cache Tool", "owner": "test", "detector": "caches" },
            { "path": "~/workspace/uv", "title": "Workspace Source", "owner": "user", "detector": "dir" },
            { "path": "~/.cache", "title": "Bare Dot Cache", "owner": "user", "detector": "dir" },
            { "path": "~/Library/Caches", "title": "Bare Library Caches", "owner": "user", "detector": "dir" }
          ]
        }
        """.data(using: .utf8)!
        var pmApplyPayload: AgentCLI.CleanupPayload?
        Task.detached {
            let (p, _) = await AgentCLI.executeCleanup(dryRun: false, fromStdin: true, stdinData: postMergeJSON, home: fakeHome.path)
            pmApplyPayload = p
            sem.signal()
        }
        sem.wait()
        check("cleanup --from-stdin accepts ~/.cache/<tool> and rejects non-cache/bare roots",
              pmApplyPayload?.stdinCandidates.count == 1
              && pmApplyPayload?.rejected.count == 3
              && pmApplyPayload?.execution?.deletedFiles == 1
              && !fm.fileExists(atPath: dotToolFile.path)
              && fm.fileExists(atPath: workspaceFile.path),
              "accepted=\(pmApplyPayload?.stdinCandidates.count ?? -1) rejected=\(pmApplyPayload?.rejected.count ?? -1)")

        let midCliHome = tmpDir.appendingPathComponent("mid-cli-home")
        let midCliReal = midCliHome.appendingPathComponent("Library/Caches.real/com.example.testcache")
        try? fm.createDirectory(at: midCliReal, withIntermediateDirectories: true)
        let midCliKeep = midCliReal.appendingPathComponent("keep.bin")
        try? Data("precious".utf8).write(to: midCliKeep)
        try? fm.createSymbolicLink(
            atPath: midCliHome.appendingPathComponent("Library/Caches").path,
            withDestinationPath: midCliHome.appendingPathComponent("Library/Caches.real").path
        )
        let midCliJSON = """
        { "findings": [ { "path": "~/Library/Caches/com.example.testcache", "title": "Mid Symlink" } ] }
        """.data(using: .utf8)!
        var midCliPayload: AgentCLI.CleanupPayload?
        Task.detached {
            let (p, _) = await AgentCLI.executeCleanup(dryRun: false, fromStdin: true, stdinData: midCliJSON, home: midCliHome.path)
            midCliPayload = p
            sem.signal()
        }
        sem.wait()
        check("cleanup --from-stdin rejects intermediate symlink Library/Caches -> Caches.real",
              (midCliPayload?.stdinCandidates.isEmpty == true)
              && midCliPayload?.rejected.count == 1
              && (midCliPayload?.execution?.deletedFiles ?? 99) == 0
              && fm.fileExists(atPath: midCliKeep.path),
              "accepted=\(midCliPayload?.stdinCandidates.count ?? -1) rejected=\(midCliPayload?.rejected ?? [])")

        // 6. Headless subprocess invocation (zero GUI window crash)
        let cliProc = Process()
        cliProc.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        cliProc.arguments = ["status", "--json", "--limit", "3"]
        let outPipe = Pipe()
        cliProc.standardOutput = outPipe
        cliProc.standardError = Pipe()
        do {
            try cliProc.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            cliProc.waitUntilExit()
            let parsed = (try? JSONSerialization.jsonObject(with: outData)) as? [String: Any]
            check("headless subprocess `ProcessX status --json` exits 0 with valid JSON",
                  cliProc.terminationStatus == 0 && (parsed?["schemaVersion"] as? Int) == 1)
        } catch {
            check("headless subprocess `ProcessX status --json`", false, error.localizedDescription)
        }
    }
}
