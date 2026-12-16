import SwiftUI

/// Observes the title object rather than the whole monitor. Reading
/// `monitor.menuBarTitle` here would subscribe this label — and so the App's
/// whole body — to every change the monitor publishes, which is exactly the
/// coupling the hidden-window gate exists to break.
private struct MenuBarLabel: View {
    @ObservedObject var title: Monitor.MenuBarTitle
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "waveform.path.ecg").symbolRenderingMode(.monochrome)
            Text(title.text).monospacedDigit()
        }
    }
}

@main
struct ProcessXApp: App {
    @StateObject private var monitor = Monitor()

    init() {
        // Headless verification paths; never reached in normal use.
        // @StateObject is lazy, so no Monitor/timer is created here.
        let args = CommandLine.arguments
        // Self-test child: crash on purpose with a stopped target published, so
        // the parent can check the emergency handler resumed it.
        if let i = args.firstIndex(of: "--cap-crash-test"), i + 2 < args.count,
           let target = pid_t(args[i + 2]) {
            CapCrashTest.run(kind: args[i + 1], target: target)
        }
        // The cap guardian: a second copy of this binary whose only job is to
        // outlive us and SIGCONT anything we left suspended. It must exit here,
        // before any NSApplication exists — it is not a second UI.
        if let i = args.firstIndex(of: "--cap-guardian"), i + 2 < args.count,
           let parent = pid_t(args[i + 1]) {
            let startSec = (i + 3 < args.count) ? (UInt64(args[i + 3]) ?? 0) : 0
            let startUsec = (i + 4 < args.count) ? (UInt64(args[i + 4]) ?? 0) : 0
            CapGuardian.run(parent: parent, listPath: args[i + 2],
                            parentStartSec: startSec, parentStartUsec: startUsec)
        }
        if args.contains("--selftest") { MainActor.assumeIsolated { SelfTest.run() } }
        AgentCLI.handleIfCLI(args)
        // The self-CPU policy gate: fresh child processes, real load, real budgets.
        if args.contains("--selfcost-child") { MainActor.assumeIsolated { SelfCost.runChild(args) } }
        if args.contains("--selfcost") { MainActor.assumeIsolated { SelfCost.runParent(args) } }
        // Headless cost breakdown of a sampling tick — no window, no view layer,
        // so it measures the sampler and nothing else.
        if let i = args.firstIndex(of: "--bench") {
            let n = (i + 1 < args.count ? Int(args[i + 1]) : nil) ?? 20
            Bench.run(iterations: n)
        }
        if let i = args.firstIndex(of: "--bench-view") {
            let n = (i + 1 < args.count ? Int(args[i + 1]) : nil) ?? 20
            MainActor.assumeIsolated { Bench.view(iterations: n) }
        }
        // The same Monitor the window drives, running for real with no view layer —
        // the control against which a window-open measurement is read.
        if let i = args.firstIndex(of: "--bench-live") {
            let n = (i + 1 < args.count ? Double(args[i + 1]) : nil) ?? 20
            MainActor.assumeIsolated { Bench.live(seconds: n) }
        }
        if let i = args.firstIndex(of: "--render"), i + 1 < args.count {
            MainActor.assumeIsolated {
                PreviewRender.run(to: args[i + 1], dark: args.contains("--dark"),
                                  rowsOnly: args.contains("--rows"),
                                  window: args.contains("--window"),
                                  expandBrowser: args.contains("--expand"),
                                  width: Self.renderWidth(args))
            }
        }
    }

    /// `--width <points>` for `--render`, defaulting to the window's 1140pt
    /// minimum. The table's name column is sized by what's left over, so a
    /// layout check is only meaningful at a stated width.
    private static func renderWidth(_ args: [String]) -> CGFloat {
        guard let i = args.firstIndex(of: "--width"), i + 1 < args.count,
              let w = Double(args[i + 1]) else { return 1140 }
        return CGFloat(w)
    }

    var body: some Scene {
        // The real app: a normal window with a Dock icon.
        WindowGroup("ProcessX") {
            MainWindow(monitor: monitor)
        }
        .defaultSize(width: 1140, height: 800)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            CommandGroup(after: .toolbar) {
                Button("Refresh Now") { monitor.tick() }.keyboardShortcut("r")
            }
        }

        // Kept as a glance, not the main event — live CPU without raising the window.
        MenuBarExtra {
            MenuContent(monitor: monitor)
        } label: {
            MenuBarLabel(title: monitor.menuBar)
        }
        .menuBarExtraStyle(.window)
    }
}
