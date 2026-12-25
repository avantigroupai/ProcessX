import AppKit
import SwiftUI

enum UI {
    static let hero: CGFloat = 34
    static let title: CGFloat = 26
    static let body: CGFloat = 16
    static let row: CGFloat = 18
    static let num: CGFloat = 16
    static let caption: CGFloat = 13
    static let chip: CGFloat = 11
    static let rowHeight: CGFloat = 46
    static let gutter: CGFloat = 24
    static let cardRadius: CGFloat = 24
    /// The trailing column that holds a row's actions — Cap, Slow down/Restore
    /// and Quit — and, in the header, the live/held order indicator. Wide
    /// enough for all three side by side: Cap and Slow down are peer buttons,
    /// so neither may be the one that gets squeezed. `Monitor.tableChrome`
    /// subtracts this before scaling the flexible columns, so it is reserved
    /// space, never something the columns can eat into.
    static let actionsWidth: CGFloat = 200
}

private func glyph(_ name: String, _ size: CGFloat) -> some View {
    Image(systemName: name).symbolRenderingMode(.monochrome).font(.system(size: size))
}

/// Version + build stamp, read from the bundle's Info.plist. `bundle.sh` stamps
/// CFBundleVersion with the build timestamp, so this string changes every build —
/// a subtle way to confirm you're running the latest one.
enum AppInfo {
    static let version: String = {
        let d = Bundle.main.infoDictionary
        let short = d?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = d?["CFBundleVersion"] as? String ?? "—"
        return "v\(short) · \(build)"
    }()
}

struct MainWindow: View {
    @ObservedObject var monitor: Monitor
    @State private var showDiskSwapInspector = false

    private var theme: AppTheme { monitor.theme }

    var body: some View {
        // Measures the window's actual content width so the table can scale
        // its columns to it. Without this, a column preference dragged wide
        // on one display just keeps that pixel width on a smaller one —
        // there is nothing else in the layout that would ever shrink it —
        // and the trailing row actions (Cap, Slow down, Quit) run off the
        // edge instead of reflowing.
        GeometryReader { proxy in
            VStack(spacing: UI.gutter) {
                header
                gauges.frame(height: 232).padding(.horizontal, UI.gutter)
                controls.padding(.horizontal, UI.gutter)
                processTable
                    .padding(.horizontal, UI.gutter)
                    .padding(.bottom, UI.gutter)
            }
            .onAppear { monitor.tableRowWidth = proxy.size.width - UI.gutter * 2 }
            .onChange(of: proxy.size.width) { _, w in monitor.tableRowWidth = w - UI.gutter * 2 }
        }
        .background(ThemeBackground(theme: theme))
        // Tell the monitor when this window is covered, minimised or closed, so
        // it can stop publishing to a window nobody can see.
        .background(WindowVisibilityReporter { monitor.setWindowVisible($0) })
        .onDisappear { monitor.setWindowVisible(false) }
        .tint(theme.accent)
        .preferredColorScheme(theme.forcedScheme)
        .frame(minWidth: 1140, minHeight: 660)
        .sheet(isPresented: $monitor.showDiskCleanupSheet) {
            EmergencyCleanupSheet(monitor: monitor, theme: theme)
        }
    }

    // MARK: header

    private var header: some View {
        HStack(spacing: 14) {
            glyph("waveform.path.ecg", 26)
            VStack(alignment: .leading, spacing: 1) {
                Text("ProcessX").font(.system(size: UI.title, weight: .semibold))
                HStack(spacing: 6) {
                    Text("macOS process & priority monitor")
                        .font(.system(size: UI.caption)).foregroundStyle(.secondary)
                    Text(AppInfo.version)
                        .font(.system(size: UI.chip, design: .monospaced)).foregroundStyle(.tertiary)
                        .help("Version and build stamp — check this matches the build you expect.")
                }
            }
            Spacer()

            themeMenu

            if !monitor.caps.isEmpty {
                Button { monitor.clearAllCaps() } label: {
                    Label("Release caps (\(monitor.caps.count))", systemImage: "speedometer")
                        .font(.system(size: UI.body, weight: .medium))
                        .padding(.horizontal, 8).padding(.vertical, 6)
                }
                .buttonStyle(.glass)
                .help("Remove every hard CPU cap — capped apps stop being suspended and run at full speed.")
            }

            if !monitor.throttled.isEmpty {
                Button { monitor.restoreAll() } label: {
                    Label("Restore all (\(monitor.throttled.count))", systemImage: "arrow.uturn.backward")
                        .font(.system(size: UI.body, weight: .medium))
                        .padding(.horizontal, 8).padding(.vertical, 6)
                }
                .buttonStyle(.glass)
            }

            Button { monitor.quickFast() } label: {
                Label("QuickFast", systemImage: "bolt.fill")
                    .symbolRenderingMode(.monochrome)
                    .font(.system(size: UI.body, weight: .semibold))
                    .padding(.horizontal, 12).padding(.vertical, 7)
            }
            .buttonStyle(ProminentAction(accent: theme.accent, accent2: theme.accent2))
            // Kill the system focus ring: as the window's default control, macOS
            // draws an accent-coloured ring around it (in the user's *System
            // Settings* accent — green here), which reads as a stray border. The
            // button stays fully clickable.
            .focusEffectDisabled()
            .help("Slow background hogs (Claude Desktop/Code, Cowork, other high-CPU background work) so the system stays snappy. Never touches the app you're using, protected system processes, or media/call apps. Fully reversible.")
        }
        .padding(.horizontal, UI.gutter)
        .padding(.top, 20)
    }

    private var themeMenu: some View {
        Menu {
            Picker("Theme", selection: $monitor.themeName) {
                ForEach(AppTheme.allCases) { t in
                    Label(t.rawValue, systemImage: t.symbol).tag(t.rawValue)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label(theme.rawValue, systemImage: theme.symbol)
                .font(.system(size: UI.caption, weight: .medium))
                .padding(.horizontal, 12).padding(.vertical, 8)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .background(.regularMaterial, in: .capsule)
        .help("Change the look")
    }

    // MARK: gauges

    private var gauges: some View {
        // Fixed height + top alignment so every card fills the same box and their
        // internal rows line up — no card can end up shorter than its neighbours.
        HStack(alignment: .top, spacing: 18) {
            GaugeCard(theme: theme, icon: "cpu", label: "CPU",
                      progress: monitor.totalCPU / 100,
                      big: monitor.cpuHistory.isEmpty ? "–" : String(format: "%.0f", monitor.totalCPU),
                      unit: "%", foot: "\(SystemStats.coreCount) cores active",
                      history: monitor.cpuHistory,
                      action: { monitor.setSort(.cpu) }, isActive: monitor.sort == .cpu)
            GaugeCard(theme: theme, icon: "display", label: "GPU",
                      progress: Double(monitor.gpu ?? 0) / 100,
                      big: monitor.gpu.map(String.init) ?? "n/a",
                      unit: monitor.gpu == nil ? "" : "%", foot: "device utilization",
                      history: monitor.gpuHistory,
                      action: { monitor.setSort(.gpu) }, isActive: monitor.sort == .gpu)
            GaugeCard(theme: theme, icon: "memorychip", label: "Memory",
                      progress: monitor.memory.total > 0
                        ? Double(monitor.memory.used) / Double(monitor.memory.total) : 0,
                      big: memNumber, unit: memUnit,
                      foot: monitor.memory.pressure == "normal"
                        ? "of \(fmtBytes(monitor.memory.total))"
                        : "pressure \(monitor.memory.pressure)",
                      alert: monitor.memory.pressure != "normal" || monitor.memory.isThrashing,
                      history: [],
                      subline: memSubline,
                      infoAction: { showDiskSwapInspector.toggle() },
                      action: { monitor.setSort(.memory) }, isActive: monitor.sort == .memory)
            GaugeCard(theme: theme, icon: "internaldrive", label: "Disk",
                      progress: monitor.disk.usedRatio,
                      big: diskFreeNumber, unit: diskFreeUnit,
                      foot: diskFoot,
                      alert: monitor.disk.health != .healthy || monitor.swapDiskDiagnosis.isHeadroomTight,
                      history: [],
                      subline: diskSubline,
                      urgentActionLabel: monitor.disk.health != .healthy ? "Clean Up" : nil,
                      urgentActionColor: monitor.disk.health == .critical ? .red : .orange,
                      urgentAction: { monitor.showDiskCleanupSheet = true },
                      action: { showDiskSwapInspector.toggle() }, isActive: showDiskSwapInspector)
                .popover(isPresented: $showDiskSwapInspector, arrowEdge: .bottom) {
                    SwapDiskInspector(
                        monitor: monitor,
                        theme: theme,
                        onSortByMemory: {
                            monitor.setSort(.memory)
                            showDiskSwapInspector = false
                        },
                        onOpenCleanup: {
                            showDiskSwapInspector = false
                            monitor.showDiskCleanupSheet = true
                        }
                    )
                }
            CountCard(theme: theme, icon: "tortoise", label: "Slowed down",
                      count: monitor.throttled.count,
                      foot: tamedFoot,
                      action: { monitor.toggleThrottledFilter() }, isActive: monitor.filterThrottledOnly)
        }
    }

    /// One line for two mechanisms: caps are rarer and more consequential, so they
    /// take the line whenever any exist.
    private var tamedFoot: String {
        if let c = monitor.caps.first {
            let extra = monitor.caps.count > 1 ? " +\(monitor.caps.count - 1) more" : ""
            return "capped: \(c.name) at \(Int(c.percent))%\(extra)"
        }
        return monitor.throttled.isEmpty
            ? "nothing throttled by ProcessX"
            : Array(Set(monitor.throttled.map(\.name))).sorted().prefix(2).joined(separator: ", ")
    }

    private var memNumber: String {
        let g = Double(monitor.memory.used) / 1_073_741_824
        return String(format: g >= 10 ? "%.0f" : "%.1f", g)
    }
    private var memUnit: String { "GB" }

    private var memSubline: String {
        let swap = monitor.memory.swapUsed > 0
            ? "Swap \(SystemStats.formatSize(monitor.memory.swapUsed))"
            : "No swap"
        let comp = "Comp \(SystemStats.formatSize(monitor.memory.compressedBytes))"
        return "\(swap) · \(comp)"
    }

    private var diskFreeNumber: String {
        let tb = Double(monitor.disk.availableBytes) / 1_099_511_627_776
        if tb >= 1 { return String(format: "%.2f", tb) }
        let gb = Double(monitor.disk.availableBytes) / 1_073_741_824
        if gb >= 1 { return String(format: gb >= 10 ? "%.0f" : "%.1f", gb) }
        return "\(monitor.disk.availableBytes / 1_048_576)"
    }

    private var diskFreeUnit: String {
        if monitor.disk.availableBytes >= 1_099_511_627_776 { return "TB" }
        if monitor.disk.availableBytes >= 1_073_741_824 { return "GB" }
        return "MB"
    }

    private var diskSubline: String {
        if monitor.disk.purgeableBytes >= 1_073_741_824 {
            return "free · +\(SystemStats.formatSize(monitor.disk.purgeableBytes)) purgeable"
        }
        return "free of \(SystemStats.formatSize(monitor.disk.totalBytes))"
    }

    private var diskFoot: String {
        let usedPct = Int((monitor.disk.usedRatio * 100).rounded())
        return "\(monitor.disk.health.label) · \(usedPct)% used"
    }

    // MARK: controls

    private var controls: some View {
        HStack(spacing: 14) {
            HStack(spacing: 9) {
                glyph("magnifyingglass", UI.body).foregroundStyle(.secondary)
                TextField("Filter apps & processes…", text: $monitor.search)
                    .textFieldStyle(.plain).font(.system(size: UI.body))
                if !monitor.search.isEmpty {
                    Button { monitor.search = "" } label: {
                        glyph("xmark.circle.fill", UI.body).foregroundStyle(.secondary)
                    }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .frame(maxWidth: 360)
            .themedCard(theme, radius: 12)

            Toggle("System", isOn: $monitor.showSystem).toggleStyle(.switch).font(.system(size: UI.caption))
            Toggle("Auto-tame", isOn: $monitor.autoTame).toggleStyle(.switch).font(.system(size: UI.caption))
                .help("Automatically slow any background process that stays above \(Int(monitor.cpuThreshold))% of a core for ~6–8s (e.g. a greedy ffmpeg encode). Bringing it to the front restores it instantly.")
            Toggle("Notify on hogs", isOn: $monitor.notifySlowProcesses).toggleStyle(.switch).font(.system(size: UI.caption))
                .help("When a background process stays above \(Int(monitor.cpuThreshold))% of a core, send a notification offering to Cap or Slow Down it — with the difference explained right there. On by default.")

            Spacer()
            Text(monitor.lastMessage ?? "\(monitor.visibleGroups.count) apps")
                .font(.system(size: UI.caption)).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: 260, alignment: .trailing)
        }
    }

    // MARK: table

    private var processTable: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                // No `resizable:` — APP / PROCESS is the flex column, sized by
                // what the other four leave over. It still gets the divider
                // line, just not a handle that would fight the fill.
                sortHeader("APP / PROCESS", .name, width: CGFloat(monitor.nameColumnWidth), trailing: false)
                sortHeader("CPU", .cpu, width: CGFloat(monitor.cpuColumnWidth), trailing: true,
                           resizable: $monitor.cpuColumnPreference)
                sortHeader("MEMORY", .memory, width: CGFloat(monitor.memoryColumnWidth), trailing: true,
                           resizable: $monitor.memoryColumnPreference)
                sortHeader("GPU", .gpu, width: CGFloat(monitor.gpuColumnWidth), trailing: true,
                           resizable: $monitor.gpuColumnPreference)
                sortHeader("PRIORITY", .priority, width: CGFloat(monitor.priorityColumnWidth), trailing: false,
                           leadingPad: 22, resizable: $monitor.priorityColumnPreference)
                // Absorbs whatever width dragging columns narrower frees up,
                // so `orderIndicator` stays pinned to the trailing edge the
                // way it always has — the same job APP/PROCESS's old
                // maxWidth: .infinity used to do by itself, before it became
                // a fixed, independently resizable column like the others.
                Spacer(minLength: 0)
                orderIndicator.frame(width: UI.actionsWidth, alignment: .trailing)
            }
            .padding(.horizontal, 22).padding(.vertical, 12)

            Divider().opacity(0.5)

            if monitor.visibleGroups.isEmpty {
                Text(emptyTableMessage)
                    .font(.system(size: UI.body)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(monitor.visibleGroups.prefix(60)) { g in
                            BigGroupRow(group: g, monitor: monitor, accent: theme.accent)
                            Divider().opacity(0.28)
                        }
                    }
                }
                // Reaching for a button is enough to say "stop moving things".
                // No click, no mode to remember — the order holds the moment the
                // pointer arrives and resumes when it leaves.
                .onHover { monitor.hoverTable($0) }
            }
        }
        .frame(maxHeight: .infinity)
        .themedCard(theme, radius: UI.cardRadius)
    }

    /// "Sampling…" is only true for the real startup gap before the first
    /// reading lands — reusing it for every other empty case (a search with
    /// no hits, "Slowed down" clicked with nothing actually throttled) reads
    /// as "still loading" and never explains why the table stays blank.
    private var emptyTableMessage: String {
        if monitor.cpuHistory.isEmpty { return "Sampling…" }
        if monitor.filterThrottledOnly { return "Nothing is slowed down or capped right now." }
        if !monitor.search.isEmpty { return "Nothing matches." }
        return "Nothing to show."
    }

    /// Says whether rows are re-ranking or being held, and lets the hold be
    /// pinned — otherwise moving the pointer away to read something re-sorts the
    /// list and loses the row you had picked out.
    private var orderIndicator: some View {
        Button { monitor.togglePin() } label: {
            HStack(spacing: 5) {
                glyph(monitor.orderPinned ? "pin.fill"
                      : (monitor.orderFrozen ? "pause.fill" : "arrow.up.arrow.down"), 9)
                Text(monitor.orderPinned ? "pinned" : (monitor.orderFrozen ? "held" : "live"))
                    .font(.system(size: UI.chip, weight: .semibold)).tracking(0.6)
            }
            .foregroundStyle(monitor.orderFrozen ? AnyShapeStyle(theme.accent) : AnyShapeStyle(.secondary))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { $0 ? NSCursor.pointingHand.set() : NSCursor.arrow.set() }
        .help(monitor.orderPinned
              ? "Row order is pinned. Click to let it re-rank live again."
              : "Rows re-rank as CPU changes, and hold still while the pointer is over the list so a button can't move out from under your click. Click to pin the order.")
    }

    // Activity-Monitor-style column header: click to sort by this column, click
    // again to flip direction. The active column is accent-tinted and shows an
    // up/down arrow; inactive columns reserve the arrow's width so titles never
    // shift when the sort changes.
    @ViewBuilder
    private func sortHeader(_ title: String, _ key: Monitor.SortKey,
                            width: CGFloat?, trailing: Bool, leadingPad: CGFloat = 0,
                            resizable: Binding<Double>? = nil) -> some View {
        let active = monitor.sort == key
        let label = HStack(spacing: 4) {
            if trailing { Spacer(minLength: 0) }
            Text(title)
            glyph(monitor.sortAscending ? "chevron.up" : "chevron.down", 9).opacity(active ? 1 : 0)
            if !trailing { Spacer(minLength: 0) }
        }
        .font(.system(size: UI.chip, weight: .semibold)).tracking(0.6)
        .foregroundStyle(active ? AnyShapeStyle(theme.accent) : AnyShapeStyle(.secondary))

        Button { monitor.setSort(key) } label: {
            Group {
                if let width {
                    label.frame(width: width, alignment: trailing ? .trailing : .leading)
                        .padding(.leading, leadingPad)
                } else {
                    label.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { $0 ? NSCursor.pointingHand.set() : NSCursor.arrow.set() }
        .help("Sort by \(title.lowercased()) — click again to reverse")
        // The handle sits at this column's own trailing edge — dragging it
        // grows or shrinks THIS column and pushes everything after it left
        // or right, Excel-style, rather than stealing width from a neighbor.
        .overlay(alignment: .trailing) { ColumnResizeHandle(width: resizable) }
    }
}

/// A hairline divider between two header columns that's actually an 11pt-wide
/// drag target — a bare 1px line is unaimable with a mouse. Dragging resizes
/// only the column it's attached to (via `width`); everything after it in the
/// row shifts left/right as a consequence of that column's frame changing,
/// the same way dragging a column border in a spreadsheet works.
private struct ColumnResizeHandle: View {
    /// nil for the flex column, which has no width of its own to drag — it
    /// gets the divider line and nothing else, rather than a handle that
    /// would appear dead because the fill immediately undoes every drag.
    var width: Binding<Double>?
    @State private var dragOrigin: Double?

    private var line: some View {
        Rectangle()
            .fill(.clear)
            .frame(width: 11)
            .overlay(Rectangle().fill(Color.primary.opacity(0.1)).frame(width: 1))
    }

    @ViewBuilder var body: some View {
        if let width {
            line
                .contentShape(Rectangle())
                .onHover { inside in
                    if inside { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() }
                }
                .gesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { value in
                            let origin = dragOrigin ?? width.wrappedValue
                            dragOrigin = origin
                            width.wrappedValue = min(
                                Monitor.columnWidthRange.upperBound,
                                max(Monitor.columnWidthRange.lowerBound, origin + value.translation.width))
                        }
                        .onEnded { _ in dragOrigin = nil }
                )
        } else {
            line
        }
    }
}

// MARK: - radial gauge

struct RadialGauge: View {
    var progress: Double
    var accent: Color
    var accent2: Color
    var track: Color
    var lineWidth: CGFloat = 11

    /// A **linear** ramp, not the angular one this started as.
    ///
    /// CoreGraphics has no hardware path for a conic gradient: it shades one in
    /// software with an `atan2f` per pixel, and re-shades the whole ring every
    /// time the trim moves. Profiling the window put `rgba64_shade_conic_RGB`
    /// plus `atan2f` at ~18% of the app's entire CPU — three rings costing more
    /// than reading the whole process table. See qa/ITERATIONS.md.
    ///
    /// The look survives the swap because on a circle the two ramps agree where
    /// it matters: the old gradient put `accent` at 12 o'clock, `accent2` at 6,
    /// and the midpoint at 3 and 9 — which is exactly what a top-to-bottom
    /// linear ramp gives. Only the easing between those points differs, and the
    /// ring is 11pt wide.
    private var ramp: LinearGradient {
        LinearGradient(colors: [accent, accent2], startPoint: .top, endPoint: .bottom)
    }

    /// The ring steps to its new value; it does not ease into it.
    ///
    /// A `.easeOut(duration: 0.5)` on the trim looked good and cost 14% of a core.
    /// Animating anything in this window makes SwiftUI rebuild the window's view
    /// graph and re-run `NSHostingView.layout` once per display frame — about
    /// 10 ms each — so a half-second ease on a two-second tick meant thirty full
    /// window layouts to move an arc. Isolating it in a `.drawingGroup()` changed
    /// nothing: the cost is the graph pass, not the rasterisation.
    ///
    /// Stepping is also the more honest reading. The number in the middle of the
    /// ring has always snapped, because the sample it came from is a two-second
    /// average with nothing in between; the ring now says the same thing.
    var body: some View {
        ZStack {
            Circle().stroke(track, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            Circle()
                .trim(from: 0, to: max(0.0001, min(1, progress)))
                .stroke(ramp, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
    }
}

private struct GaugeCard: View {
    var theme: AppTheme
    var icon: String
    var label: String
    var progress: Double
    var big: String
    var unit: String
    var foot: String
    var alert: Bool = false
    var history: [Double]
    var subline: String? = nil
    var infoAction: (() -> Void)? = nil
    var urgentActionLabel: String? = nil
    var urgentActionColor: Color = .orange
    var urgentAction: (() -> Void)? = nil
    /// Clicking the card drives the table below (sort by this column). nil
    /// leaves the card inert — plain display, no button chrome.
    var action: (() -> Void)?
    /// Whether this card's metric is the table's current sort column —
    /// mirrors the accent tint `sortHeader` gives the active column.
    var isActive: Bool = false

    // Match the ring exactly: brand accent until critical (>85%), then red. A
    // separate orange band here made the sparkline disagree with its own ring.
    private var severity: Color {
        progress > 0.85 ? .red : theme.accent
    }

    var body: some View {
        Group {
            if let action {
                // contentShape is not optional decoration here: without it a
                // Button only accepts clicks on the icon/ring/text pixels
                // actually drawn inside `content`, not the padding and gaps
                // around them — most of a click anywhere else on the card
                // silently misses, which reads as "needs two clicks."
                Button(action: action) { content.contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .onHover { $0 ? NSCursor.pointingHand.set() : NSCursor.arrow.set() }
            } else {
                content
            }
        }
        .overlay(RoundedRectangle(cornerRadius: UI.cardRadius)
            .strokeBorder(theme.accent, lineWidth: 2).opacity(isActive ? 1 : 0))
    }

    private var content: some View {
        VStack(spacing: 12) {
            HStack(spacing: 7) {
                glyph(icon, UI.caption).foregroundStyle(.secondary)
                Text(label).font(.system(size: UI.caption, weight: .medium)).foregroundStyle(.secondary)
                Spacer()
                if let infoAction {
                    Button(action: infoAction) {
                        glyph("info.circle", UI.caption).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Inspect Disk, Swap & VM Pressure diagnostics")
                }
                if let urgentActionLabel, let urgentAction {
                    Button(action: urgentAction) {
                        Text(urgentActionLabel)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(urgentActionColor, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Open Emergency Disk Cleanup")
                }
                if alert { glyph("exclamationmark.triangle.fill", UI.caption).foregroundStyle(.orange) }
            }
            ZStack {
                RadialGauge(progress: progress,
                            accent: progress > 0.85 ? .red : theme.accent,
                            accent2: progress > 0.85 ? .orange : theme.accent2,
                            track: theme.gaugeTrack)
                    .frame(width: 116, height: 116)
                HStack(alignment: .firstTextBaseline, spacing: 1) {
                    Text(big).font(.system(size: UI.hero, weight: .semibold))
                        .monospacedDigit().minimumScaleFactor(0.5).lineLimit(1)
                    Text(unit).font(.system(size: UI.body, weight: .medium)).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
            }
            // Always reserve the sparkline row so Memory (which has no history to
            // plot) is exactly as tall as CPU/GPU. Otherwise it renders ~26px short.
            Group {
                if history.count > 1 {
                    Sparkline(values: history, color: severity)
                } else if let subline {
                    Text(subline)
                        .font(.system(size: UI.chip))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                } else {
                    Color.clear
                }
            }
            .frame(height: 26)
            Text(foot).font(.system(size: UI.chip)).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 18).padding(.horizontal, 16)
        .themedCard(theme, radius: UI.cardRadius)
    }
}

private struct CountCard: View {
    var theme: AppTheme
    var icon: String
    var label: String
    var count: Int
    var foot: String
    /// Clicking the card filters the table below to just this set. nil leaves
    /// the card inert — plain display, no button chrome.
    var action: (() -> Void)?
    /// Whether the table is currently filtered down to this card's set.
    var isActive: Bool = false

    var body: some View {
        Group {
            if let action {
                // contentShape is not optional decoration here: without it a
                // Button only accepts clicks on the icon/ring/text pixels
                // actually drawn inside `content`, not the padding and gaps
                // around them — most of a click anywhere else on the card
                // silently misses, which reads as "needs two clicks."
                Button(action: action) { content.contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .onHover { $0 ? NSCursor.pointingHand.set() : NSCursor.arrow.set() }
            } else {
                content
            }
        }
        .overlay(RoundedRectangle(cornerRadius: UI.cardRadius)
            .strokeBorder(theme.accent, lineWidth: 2).opacity(isActive ? 1 : 0))
    }

    private var content: some View {
        VStack(spacing: 12) {
            HStack(spacing: 7) {
                glyph(icon, UI.caption).foregroundStyle(.secondary)
                Text(label).font(.system(size: UI.caption, weight: .medium)).foregroundStyle(.secondary)
                Spacer()
            }
            ZStack {
                Circle().stroke(theme.gaugeTrack, lineWidth: 11).frame(width: 116, height: 116)
                    .opacity(count > 0 ? 1 : 0.5)
                if count > 0 {
                    Circle().stroke(theme.accent.opacity(0.5), lineWidth: 11).frame(width: 116, height: 116)
                }
                Text("\(count)").font(.system(size: UI.hero + 4, weight: .semibold)).monospacedDigit()
            }
            Spacer().frame(height: 26)
            Text(foot).font(.system(size: UI.chip)).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 18).padding(.horizontal, 16)
        .themedCard(theme, radius: UI.cardRadius)
    }
}

struct Sparkline: View {
    var values: [Double]
    var color: Color
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let maxV = max(values.max() ?? 1, 1)
            let pts = values.enumerated().map { i, v in
                CGPoint(x: CGFloat(i) / CGFloat(max(values.count - 1, 1)) * w,
                        y: h - CGFloat(min(v, maxV) / maxV) * (h - 2) - 1)
            }
            ZStack {
                Path { p in
                    guard let f = pts.first else { return }
                    p.move(to: CGPoint(x: f.x, y: h)); pts.forEach { p.addLine(to: $0) }
                    p.addLine(to: CGPoint(x: pts.last!.x, y: h)); p.closeSubpath()
                }.fill(color.opacity(0.12))
                Path { p in
                    guard let f = pts.first else { return }
                    p.move(to: f); pts.dropFirst().forEach { p.addLine(to: $0) }
                }.stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
        }
    }
}

// MARK: - rows

struct BigGroupRow: View {
    var group: ProcGroup
    /// Deliberately **not** `@ObservedObject`. `Monitor` is a plain
    /// `ObservableObject`, so every `@Published` change invalidates every view
    /// that observes it — and a tick changes eight of them. With sixty rows on
    /// screen that was sixty subscriptions being torn through eight times per
    /// tick to reach a conclusion the parent had already reached. `MainWindow`
    /// observes the monitor; when it re-renders, rows are rebuilt with fresh
    /// values, and SwiftUI skips the ones whose values did not change.
    let monitor: Monitor
    var accent: Color
    /// Opens the row on first draw. Only `--render` sets this: ImageRenderer never
    /// delivers the click that would otherwise expand a row, so without it the
    /// headless preview can only ever show collapsed rows.
    var startExpanded = false
    /// nil until the disclosure is actually clicked — which is what lets
    /// `startExpanded` supply the initial value without a custom init.
    @State private var toggledOpen: Bool?
    private var expanded: Bool { toggledOpen ?? startExpanded }
    @State private var hovering = false
    @State private var confirmBulk = false
    @State private var showInfo = false
    /// Set when a cap was chosen but the one-time explainer hasn't been accepted.
    @State private var pendingCap: Double?

    /// A browser opens to show tabs and renderers even when it is a single
    /// process, so process count alone is the wrong test.
    private var canExpand: Bool { group.count > 1 || monitor.isBrowser(group) }

    private var ourThrottled: Int { group.throttledByUs }
    private var capRecord: CapRecord? { monitor.cap(forKey: group.key) }

    private var info: ProcInfo {
        ProcessCatalog.describe(name: group.name, path: group.procs.first?.path ?? "", kind: group.kind)
    }
    private var rowTooltip: String {
        "\(info.title) — \(info.category)\n\(info.detail)"
        + (group.count > 1 ? "\n\(group.count) processes" : "")
        + (capRecord.map {
            let via = $0.origin == "asys" ? " via ASYS" : ""
            return $0.paused
                ? String(format: "\nCapped at %d%% of a core%@ — paused while the app is in front", Int($0.percent), via)
                : String(format: "\nCapped at %d%% of a core%@ — currently %.1f%%", Int($0.percent), via, $0.achieved)
        } ?? "")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                HStack(spacing: 11) {
                    DisclosureChevron(expanded: expanded, accent: accent) { toggledOpen = !expanded }
                        .opacity(canExpand ? 1 : 0).disabled(!canExpand)

                    glyph(kindIcon, UI.body).foregroundStyle(.secondary).frame(width: 18)
                    Text(group.name).font(.system(size: UI.row, weight: .medium)).lineLimit(1)
                    if group.count > 1 {
                        Text("×\(group.count)").font(.system(size: UI.caption)).foregroundStyle(.secondary)
                    }
                    if monitor.model.isFront(group.key) { Pill(text: "active app", tone: .green, accent: accent) }
                    if ourThrottled > 0 {
                        Pill(text: ourThrottled == group.count ? "slowed" : "\(ourThrottled) slowed", tone: .accent, accent: accent)
                    }
                    if let c = capRecord {
                        let originTag = c.origin == "asys" ? " [asys]" : ""
                        Pill(text: "capped \(Int(c.percent))%\(originTag)", tone: .warn, accent: accent)
                    }
                    Button { showInfo = true } label: {
                        glyph("info.circle", UI.caption).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .opacity(hovering || showInfo ? 1 : 0)
                    .help("What is this?")
                    .popover(isPresented: $showInfo, arrowEdge: .bottom) {
                        ProcessInfoCard(info: info, count: group.count)
                    }
                }
                .frame(width: CGFloat(monitor.nameColumnWidth), alignment: .leading)
                // Aiming at a disclosure triangle is a needless precision task when
                // everything beside it — icon, name, count, pills — is inert. The
                // whole leading strip is the target; the buttons inside it (info,
                // and the actions further right) still take their own clicks first.
                .contentShape(Rectangle())
                .onTapGesture { if canExpand { toggledOpen = !expanded } }

                CPUCell(pct: group.cpu, accent: accent).frame(width: CGFloat(monitor.cpuColumnWidth), alignment: .trailing)
                Text(fmtBytes(group.mem)).font(.system(size: UI.num)).monospacedDigit()
                    .frame(width: CGFloat(monitor.memoryColumnWidth), alignment: .trailing)
                CPUCell(pct: group.gpu, accent: accent).frame(width: CGFloat(monitor.gpuColumnWidth), alignment: .trailing)
                priorityCell.frame(width: CGFloat(monitor.priorityColumnWidth), alignment: .leading).padding(.leading, 22)
                // See the header's matching Spacer: APP/PROCESS is now a
                // fixed, resizable column rather than the thing that used to
                // absorb all leftover width, so something else has to.
                Spacer(minLength: 0)
                actions.frame(width: UI.actionsWidth, alignment: .trailing)
            }
            .padding(.horizontal, 22).frame(height: UI.rowHeight)
            .background(hovering ? Color.primary.opacity(0.06) : .clear)
            .onHover { hovering = $0 }
            .help(rowTooltip)

            if expanded {
                if monitor.isBrowser(group) {
                    browserDetail
                } else {
                    ForEach(group.procs.sorted { $0.cpuPct > $1.cpuPct }.prefix(15), id: \.pid) { p in
                        BigChildRow(proc: p, monitor: monitor, accent: accent)
                    }
                }
            }
        }
        .onChange(of: expanded) { _, now in
            if now, monitor.isBrowser(group) { monitor.refreshTabs(group.name) }
        }
        .confirmationDialog("Slow down all \(group.count) \(group.name) processes?",
                            isPresented: $confirmBulk, titleVisibility: .visible) {
            Button("Slow down \(group.count) processes") {
                monitor.throttleGroup(group)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This moves every process in \(group.name) into the background band. Reversible with Restore.")
        }
        // Shown once, before the first cap of the session's lifetime: a cap is a
        // different bargain from Slow down and the user has to be told which one
        // they're taking.
        .confirmationDialog("Cap \(group.name) at \(Int(pendingCap ?? 0))% of a core?",
                            isPresented: Binding(get: { pendingCap != nil },
                                                 set: { if !$0 { pendingCap = nil } }),
                            titleVisibility: .visible) {
            Button("Cap it") {
                if let p = pendingCap {
                    monitor.capAcknowledged = true
                    monitor.setCap(group, percent: p)
                }
                pendingCap = nil
            }
            Button("Cancel", role: .cancel) { pendingCap = nil }
        } message: {
            Text("""
                 A cap works differently from Slow down. Instead of changing scheduling \
                 priority, ProcessX repeatedly suspends and resumes the app to hold it \
                 under the percentage.

                 While suspended it cannot respond: network connections can time out, \
                 timers drift, and the app may beachball if it's on screen. Media and \
                 call apps, system processes and the app you're using are never capped, \
                 and bringing a capped app to the front releases the cap instantly.
                 """)
        }
    }

    private var kindIcon: String {
        switch group.kind {
        case .app: return "app.dashed"
        case .cli: return "terminal"
        case .daemon: return "gearshape"
        }
    }

    @ViewBuilder private var priorityCell: some View {
        if let c = capRecord {
            VStack(alignment: .leading, spacing: 1) {
                let originTag = c.origin == "asys" ? " [asys]" : ""
                Pill(text: "cap \(Int(c.percent))%\(originTag)", tone: c.paused ? .neutral : .warn, accent: accent)
                Text(c.paused ? "paused" : String(format: "at %.1f%%", c.achieved))
                    .font(.system(size: UI.chip)).monospacedDigit().foregroundStyle(.tertiary)
            }
        } else if ourThrottled > 0 && ourThrottled == group.count {
            Pill(text: "background", tone: .accent, accent: accent)
        } else if ourThrottled > 0 {
            Pill(text: "mixed", tone: .neutral, accent: accent)
        } else {
            Text("normal").font(.system(size: UI.caption)).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var actions: some View {
        if group.isCritical || !group.actionable {
            HStack(spacing: 5) {
                glyph("lock", UI.chip); Text("protected").font(.system(size: UI.chip))
            }
            .foregroundStyle(.tertiary)
            .help("Protected — slowing this would hurt system stability")
        } else {
            HStack(spacing: 6) {
                // capMenu / Uncap goes first, not between the two buttons: it keeps
                // the destructive QuitMenu (a power-symbol icon, easy to
                // mistake for a similarly-sized neighbor at a glance) as far
                // as possible from any other icon — separated by the whole
                // width of Slow down/Restore rather than sitting right next
                // to it.
                if capRecord != nil {
                    Button("Uncap") { monitor.clearCap(group) }
                        .buttonStyle(.glassProminent)
                        .font(.system(size: UI.caption))
                        .help("Stop suspending \(group.name) — runs at full speed again. Right-click to adjust cap percentage.")
                        .accessibilityLabel("Uncap \(group.name)")
                        .contextMenu {
                            ForEach(Monitor.capChoices, id: \.self) { pct in
                                Button("Change to \(Int(pct))% of a core") { requestCap(pct) }
                            }
                        }
                } else if let refusal = monitor.capRefusal(group),
                          Policy.capControl(groupName: group.name, refusal: refusal, capped: false).kind == .disabledTerminal {
                    disabledCap(refusal)
                } else {
                    capMenu
                }
                if ourThrottled > 0 {
                    Button("Restore") { monitor.restoreGroup(group) }
                        .buttonStyle(.glass).font(.system(size: UI.caption))
                        .help("Return \(group.name) to normal scheduling priority.")
                } else {
                    Button("Slow down") {
                        // Big apps (a browser is 90+ helpers) get a confirm so a stray
                        // click can't silently background a whole tree.
                        if group.count > 8 { confirmBulk = true } else { monitor.throttleGroup(group) }
                    }
                    .buttonStyle(.glass).font(.system(size: UI.caption))
                    .help("Soft CPU throttle — lowers \(group.name)'s scheduling priority so the system favors other work under contention. It keeps running and can still respond, just slower under load. Gentler than Cap, and reversible any time with Restore.")
                }
                QuitMenu(title: group.name, refusal: monitor.quitRefusal(group), count: group.count) {
                    monitor.quitGroup(group, mode: $0)
                }
            }
        }
    }

    /// Cap is a button in its own right, styled exactly like Slow down beside
    /// it, because the two are peer answers to the same question — the row's
    /// two ways to make a hog stop hurting. It stays a *menu* button rather
    /// than a plain one only because a cap needs a percentage before it can be
    /// applied; the sharper-tool caution lives in the one-time explainer
    /// dialog and the tooltip, not in hiding the control.
    private var capMenu: some View {
        let refusal = capRecord == nil ? monitor.capRefusal(group) : nil
        return Menu {
            if let refusal {
                // The only item, and the reason the button stays *enabled*
                // when a group can't be capped: a disabled button that does
                // nothing on click leaves "why is Cap greyed out for iTerm?"
                // as a question the UI never answers. Clicking it answers it.
                Text("Can't cap \(group.name) — \(refusal)")
                Text("Slow down still works: it lowers priority instead of suspending.")
            } else {
                if let c = capRecord {
                    Text(c.paused
                         ? "Capped at \(Int(c.percent))% — paused while in front"
                         : String(format: "Capped at %d%% — currently %.1f%%", Int(c.percent), c.achieved))
                    Button("Remove cap") { monitor.clearCap(group) }
                    Divider()
                }
                ForEach(Monitor.capChoices, id: \.self) { pct in
                    Button("Cap at \(Int(pct))% of a core") { requestCap(pct) }
                }
            }
        } label: {
            Text(capRecord == nil ? "Cap" : "Capped")
        }
        // .button (not .borderlessButton) is what makes a button style apply
        // at all: it renders the menu as an ordinary button that happens to
        // open a menu. As a borderless menu it drew as a bare icon no matter
        // what style was set on it.
        //
        // .glassProminent, not the plain .glass that Slow down uses, because
        // a menu button does not pick up the ambient .tint the way a plain
        // Button does — under .glass it came out neutral grey next to a blue
        // Slow down. Prominent tints it from the same accent, so the two
        // finally read as the peer actions they are.
        .menuStyle(.button)
        .buttonStyle(.glassProminent)
        .tint(accent)
        .font(.system(size: UI.caption))
        .menuIndicator(.hidden)
        .fixedSize()
        // Dimmed rather than disabled — see the refusal branch above.
        .opacity(refusal == nil ? 1 : 0.55)
        .help(refusal.map { "Can't cap \(group.name) — \($0). Slow down still works: it lowers priority instead of suspending." }
              ?? "Hard CPU cap — holds \(group.name) under a set percentage by suspending and resuming it. Stricter than Slow down, and blunter: a suspended app can't respond until it's resumed.")
    }

    /// Grey, disabled Cap. The button itself does not take a click, so the
    /// reason lives on an enabled info control beside it, on the container's
    /// help, and on the accessibility label. A stale action still goes through
    /// `requestCap`, which repeats the warning.
    private func disabledCap(_ refusal: String) -> some View {
        let help = "Can't cap \(group.name) — \(refusal)"
        return HStack(spacing: 4) {
            Button("Cap") {}
                .buttonStyle(.glass)
                .foregroundStyle(.secondary)
                .disabled(true)
                .font(.system(size: UI.caption))
                .accessibilityLabel("Cap unavailable for \(group.name)")
                .accessibilityValue(refusal)
                .accessibilityHint("Suspending a process with a controlling terminal can interrupt the shell and terminal input.")
            Button {
                monitor.lastMessage = help
            } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: UI.caption))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Why Cap is unavailable for \(group.name)")
            .accessibilityHint(refusal)
            .help(help)
        }
        .help(help)
        .accessibilityElement(children: .contain)
    }

    private func requestCap(_ pct: Double) {
        if let why = monitor.computeCapRefusal(group) {
            monitor.lastMessage = "Can't cap \(group.name) — \(why)"
            pendingCap = nil
            return
        }
        if monitor.capAcknowledged { monitor.setCap(group, percent: pct) } else { pendingCap = pct }
    }

    // A browser expands into two halves, because neither half is the whole
    // answer: the tabs have names but no numbers, the renderers have numbers but
    // no names, and macOS won't join them.
    //
    // Renderers come first. The tab list is unbounded — a real browser here had
    // 56 of them — so putting it on top buried the only measured numbers in the
    // row under a screen and a half of names, and expanding Chrome to find a CPU
    // hog showed you everything except the CPU. The half with numbers goes where
    // it is visible the moment the row opens.
    @ViewBuilder private var browserDetail: some View {
        browserRendererList
        browserTabList
    }

    // Real tabs for a scriptable browser: names you recognise, double-click to
    // jump. (macOS won't map a renderer PID to a tab, so we ask the browser.)
    @ViewBuilder private var browserTabList: some View {
        if monitor.tabsNotPermitted.contains(group.name) {
            TabsPermissionRow(appName: group.name)
        } else if let tabs = monitor.browserTabs[group.name] {
            if tabs.isEmpty {
                TabsInfoRow(text: "No open tabs in \(group.name).")
            } else {
                SectionRow(title: "Tabs", count: tabs.count, accent: accent)
                ForEach(tabs) { tab in
                    TabRow(tab: tab, appName: group.name, monitor: monitor, accent: accent)
                }
            }
        } else {
            TabsInfoRow(text: "Reading tabs…")
        }
    }

    // The measurable half. Per-renderer CPU and memory are real; the mapping to
    // a tab is the part that doesn't exist, so the caption says so outright
    // rather than letting the adjacency imply a pairing.
    @ViewBuilder private var browserRendererList: some View {
        let b = BrowserProcs.breakdown(for: group, model: monitor.model)
        if !b.isEmpty {
            SectionRow(title: b.shared ? "Web page processes" : "Renderer processes",
                       count: b.renderers.count, accent: accent,
                       cpu: b.rendererCPU, mem: b.rendererMem)

            let onScreen = BrowserProcs.onScreen(tabs: monitor.browserTabs[group.name], shared: b.shared)
            if case .several(let titles) = onScreen {
                OnScreenRow(titles: titles)
            }
            let rowName = BrowserProcs.rowName(onScreen: onScreen, visibleRenderers: b.visibleCount)
            ForEach(b.renderers.prefix(Self.rendererLimit), id: \.pid) { p in
                RendererRow(proc: p, monitor: monitor, accent: accent,
                            isExtension: b.extensionPIDs.contains(p.pid),
                            name: rowName)
            }
            if b.renderers.count > Self.rendererLimit {
                let rest = b.renderers.dropFirst(Self.rendererLimit)
                RollupRow(text: "+\(rest.count) quieter renderers",
                          cpu: rest.reduce(0) { $0 + $1.cpuPct },
                          mem: rest.reduce(0) { $0 + $1.rss })
            }
            if b.supportCount > 0 {
                RollupRow(text: "Support processes (GPU, networking, utilities) ×\(b.supportCount)",
                          cpu: b.supportCPU, mem: b.supportMem)
            }
            TabsInfoRow(text: rendererNote(b, onScreen: onScreen), wraps: true)
        }
    }

    private static let rendererLimit = 8

    private func rendererNote(_ b: BrowserProcs.Breakdown, onScreen: BrowserProcs.OnScreen) -> String {
        if b.shared {
            return "macOS reparents WebKit page processes away from Safari and shares them "
                 + "with every app that shows web content, so these aren't all Safari's — "
                 + "and none of them can be traced back to a named tab."
        }
        var parts = ["\(b.visibleCount) of \(b.tabRenderers.count) page renderers sit above the "
                   + "background band, where the browser parks the renderers of hidden tabs."]
        if b.extensionCount > 0 {
            parts.append("\(b.extensionCount) more run extensions rather than any tab.")
        }
        // The gap between "above the band" and "on screen" is the whole caveat,
        // so state it in numbers the reader can check against the rows above.
        switch onScreen {
        case .unknown: break
        case .one(let title):
            parts.append("\u{201C}\(title)\u{201D} is the only tab on screen.")
        case .several(let titles):
            parts.append("Only \(titles.count) tabs are on screen, though: the band means "
                       + "\u{201C}not parked\u{201D} rather than \u{201C}visible\u{201D}, because "
                       + "\(group.name) demotes a hidden tab's renderer lazily.")
        }
        parts.append("macOS won't map a renderer to a tab, and \(group.name) shares one renderer "
                   + "across same-site tabs — so a hot renderer narrows it down; only a lone tab "
                   + "on screen names it.")
        return parts.joined(separator: " ")
    }
}

/// Header inside an expanded row: names the half you're looking at, and totals
/// it in the same columns as the rows beneath so the numbers line up.
private struct SectionRow: View {
    let title: String
    let count: Int
    var accent: Color
    var cpu: Double? = nil
    var mem: UInt64? = nil

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(title.uppercased())
                    .font(.system(size: UI.chip, weight: .semibold)).foregroundStyle(.secondary)
                    .tracking(0.6)
                Text("\(count)").font(.system(size: UI.chip)).monospacedDigit().foregroundStyle(.tertiary)
            }
            .padding(.leading, 60).frame(maxWidth: .infinity, alignment: .leading)

            Group {
                if let cpu {
                    Text(String(format: "%.1f%%", cpu))
                        .font(.system(size: UI.chip)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .frame(width: 180, alignment: .trailing)
            Group {
                if let mem {
                    Text(fmtBytes(mem))
                        .font(.system(size: UI.chip)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .frame(width: 100, alignment: .trailing)
            Spacer().frame(width: 282)
        }
        .padding(.horizontal, 22).frame(height: 26)
        .background(Color.primary.opacity(0.04))
    }
}

/// One renderer. The numbers are measured; the name, when there is one, is
/// inferred — a renderer above the background band is serving a tab that's on
/// screen, so with a single tab on screen there is only one name it can have.
/// Everything past that is a shortlist, and the row prints it as one.
private struct RendererRow: View {
    var proc: ProcSample
    let monitor: Monitor
    var accent: Color
    var isExtension = false
    var name: BrowserProcs.RowName = .none
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 9) {
                glyph("squares.leading.rectangle", UI.caption).foregroundStyle(.secondary).frame(width: 16)
                Text("Renderer").font(.system(size: UI.caption)).foregroundStyle(.secondary)
                Text(verbatim: "\(proc.pid)").font(.system(size: UI.chip)).foregroundStyle(.tertiary).monospacedDigit()
                if monitor.isThrottledByUs(proc.pid) {
                    Pill(text: monitor.origin(proc.pid) == .auto ? "auto-slowed" : "slowed",
                         tone: .accent, accent: accent)
                } else if isExtension {
                    Pill(text: "extension", tone: .neutral, accent: accent)
                } else if BrowserProcs.isVisible(proc) {
                    // Not "visible tab": the caption below this list spells out
                    // that the band means not-parked, and the pill is the more
                    // prominent of the two — it cannot assert what the caption
                    // spends a sentence retracting. A renderer above the band may
                    // be serving a tab that left the screen minutes ago.
                    Pill(text: "not parked", tone: .green, accent: accent)
                } else {
                    Pill(text: "parked", tone: .neutral, accent: accent)
                }
                if BrowserProcs.isVisible(proc), !isExtension { nameLabel }
            }
            .padding(.leading, 60).frame(maxWidth: .infinity, alignment: .leading)

            CPUCell(pct: proc.cpuPct, accent: accent, small: true).frame(width: CGFloat(monitor.cpuColumnWidth), alignment: .trailing)
            Text(fmtBytes(proc.rss)).font(.system(size: UI.caption)).monospacedDigit()
                .foregroundStyle(.secondary).frame(width: CGFloat(monitor.memoryColumnWidth), alignment: .trailing)
            CPUCell(pct: proc.gpuPct, accent: accent, small: true).frame(width: CGFloat(monitor.gpuColumnWidth), alignment: .trailing)
            Spacer().frame(width: CGFloat(monitor.priorityColumnWidth) + 22)
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                if monitor.isThrottledByUs(proc.pid) {
                    Button("Restore") { monitor.restore(pids: [proc.pid]) }
                        .buttonStyle(.glass).font(.system(size: UI.chip))
                } else if monitor.isProtected(proc) {
                    glyph("lock", UI.chip).foregroundStyle(.tertiary)
                } else {
                    Button("Slow") { monitor.throttle(pids: [proc.pid], origin: .manual, manual: true) }
                        .buttonStyle(.glass).font(.system(size: UI.chip))
                        .opacity(hovering ? 1 : 0.55)
                }
                // Ending one renderer closes the pages it serves — the browser
                // survives and shows its own crashed-tab placeholder.
                if monitor.isQuittable(proc) {
                    QuitMenu(title: "Renderer \(proc.pid)", glyphSize: UI.caption) {
                        monitor.quit(pid: proc.pid, mode: $0)
                    }
                    .opacity(hovering ? 1 : 0.55)
                }
            }
            .frame(width: UI.actionsWidth, alignment: .trailing)
        }
        .padding(.horizontal, 22).frame(height: 36)
        .background(hovering ? Color.primary.opacity(0.05) : Color.primary.opacity(0.02))
        .onHover { hovering = $0 }
        .help(rowHelp)
    }

    /// The inferred half of the row, kept quieter than the measured half: dim,
    /// single-line, and truncating rather than pushing the numbers around.
    @ViewBuilder private var nameLabel: some View {
        switch name {
        case .none:
            EmptyView()
        case .name(let title):
            Text(title)
                .font(.system(size: UI.caption)).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.tail)
        case .maybe(let title):
            Text("maybe \(title)")
                .font(.system(size: UI.caption)).foregroundStyle(.tertiary)
                .lineLimit(1).truncationMode(.tail)
        case .oneOf(let k):
            Text("1 of \(k) on screen")
                .font(.system(size: UI.chip)).foregroundStyle(.tertiary).lineLimit(1)
        }
    }

    /// Hovering is where the caveat belongs — the row has to stay scannable, but
    /// nobody should act on an inferred name without being told it's inferred.
    private var rowHelp: String {
        if isExtension {
            return "An extension's process, not a tab — Chrome runs extensions in renderers too. "
                 + "PID \(proc.pid)"
        }
        guard BrowserProcs.isVisible(proc) else {
            return "Parked in the background band, where the browser puts renderers for hidden "
                 + "tabs. PID \(proc.pid)"
        }
        switch name {
        case .none, .oneOf:
            return "Above the background band, so it hasn't been parked as a hidden tab. That is "
                 + "not the same as being on screen — the browser demotes a hidden tab's renderer "
                 + "lazily. PID \(proc.pid)"
        case .name(let title):
            return "\u{201C}\(title)\u{201D} is the only tab on screen and this is the only renderer "
                 + "above the background band, so it is almost certainly serving it. Almost: a "
                 + "hidden tab playing media also sits above the band. PID \(proc.pid)"
        case .maybe(let title):
            return "\u{201C}\(title)\u{201D} is the only tab on screen, and this is one of several "
                 + "renderers that could be serving it. macOS won't say which. PID \(proc.pid)"
        }
    }
}

/// The names, stated once, where they claim nothing about any single row: these
/// are the tabs you can actually see, and the hot renderer above is serving one
/// of them — or a tab you closed the view of a minute ago.
private struct OnScreenRow: View {
    let titles: [String]

    private var line: String {
        // Long enough that a page title stays recognisable, short enough that one
        // verbose tab can't push the others off the line.
        let shown = titles.prefix(6).map { $0.count > 60 ? String($0.prefix(59)) + "\u{2026}" : $0 }
        let more = titles.count > 6 ? " · +\(titles.count - 6) more" : ""
        return "On screen now: " + shown.joined(separator: " · ") + more
    }

    // Laid out like the caption rather than like a row: a leading glyph in an
    // HStack pins the text to one line, and the whole point of this line is that
    // it wraps rather than hiding the last name behind an ellipsis.
    var body: some View {
        Text(line)
            .font(.system(size: UI.chip)).foregroundStyle(.tertiary)
            .lineLimit(3).fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 60).padding(.trailing, 120).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(minHeight: 30)
            .background(Color.primary.opacity(0.02))
        .help("The active tab of each browser window. One of the renderers below is serving each "
              + "of them; macOS won't say which.")
    }
}

/// The tail of a long list, summed rather than listed.
private struct RollupRow: View {
    let text: String
    let cpu: Double
    let mem: UInt64

    var body: some View {
        HStack(spacing: 0) {
            Text(text).font(.system(size: UI.caption)).foregroundStyle(.tertiary).lineLimit(1)
                .padding(.leading, 85).frame(maxWidth: .infinity, alignment: .leading)
            Text(String(format: "%.1f%%", cpu))
                .font(.system(size: UI.caption)).monospacedDigit().foregroundStyle(.tertiary)
                .frame(width: 180, alignment: .trailing)
            Text(fmtBytes(mem))
                .font(.system(size: UI.caption)).monospacedDigit().foregroundStyle(.tertiary)
                .frame(width: 100, alignment: .trailing)
            Spacer().frame(width: 282)
        }
        .padding(.horizontal, 22).frame(height: 32)
        .background(Color.primary.opacity(0.02))
    }
}

private struct TabRow: View {
    let tab: BrowserTab
    let appName: String
    let monitor: Monitor
    var accent: Color
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 9) {
            glyph("globe", UI.caption).foregroundStyle(.secondary).frame(width: 16)
            Text(tab.displayName)
                .font(.system(size: UI.caption)).lineLimit(1)
            if !tab.host.isEmpty {
                Text(tab.host).font(.system(size: UI.chip)).foregroundStyle(.tertiary).lineLimit(1)
            }
            // "frontmost" can only be true of one tab, but `active` is per
            // window — the script marks the active tab of every window, so four
            // open windows put the badge on four different tabs at once. Window
            // 1 is the front window in AppleScript's ordering, so only its
            // active tab gets the strong word; the rest are merely on screen,
            // which is what they are.
            if tab.active {
                Pill(text: tab.windowIndex == 1 ? "frontmost" : "on screen",
                     tone: .accent, accent: accent)
            }
            Spacer(minLength: 12)
            Button { monitor.jumpToTab(tab, appName: appName) } label: {
                HStack(spacing: 4) { glyph("arrow.up.forward", UI.chip); Text("Jump") }
                    .font(.system(size: UI.chip))
            }
            .buttonStyle(.glass)
            .opacity(hovering ? 1 : 0)
            .accessibilityLabel("Switch to tab \(tab.displayName)")
        }
        .padding(.leading, 60).padding(.trailing, 22).frame(height: 36)
        .contentShape(Rectangle())
        .background(hovering ? Color.primary.opacity(0.05) : Color.primary.opacity(0.02))
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) { monitor.jumpToTab(tab, appName: appName) }
        .help("Double-click to switch to this tab")
    }
}

private struct TabsInfoRow: View {
    let text: String
    /// The renderer caption is a paragraph, not a status line — it has to wrap
    /// rather than truncate, because the caveat is the point of it.
    var wraps = false
    var body: some View {
        Text(text)
            .font(.system(size: wraps ? UI.chip : UI.caption)).foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 60).padding(.trailing, 120)
            .padding(.vertical, wraps ? 9 : 0)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(minHeight: 34)
            .background(Color.primary.opacity(0.02))
    }
}

private struct TabsPermissionRow: View {
    let appName: String
    var body: some View {
        HStack(spacing: 8) {
            glyph("lock.shield", UI.caption).foregroundStyle(.secondary).frame(width: 16)
            Text("Allow ProcessX to control \(appName) to list and jump to its tabs.")
                .font(.system(size: UI.caption)).foregroundStyle(.secondary).lineLimit(1)
            Button("Open Settings…") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                    NSWorkspace.shared.open(url)
                }
            }
            .buttonStyle(.glass).font(.system(size: UI.chip))
            Spacer()
        }
        .padding(.leading, 60).padding(.trailing, 22).frame(height: 40)
        .background(Color.primary.opacity(0.02))
    }
}

// "What is this?" popover — a plain-language explanation of a process, its path,
// and a web-lookup fallback for anything the catalog doesn't recognise.
private struct ProcessInfoCard: View {
    let info: ProcInfo
    var count: Int = 1

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                glyph("info.circle", UI.title - 6).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(info.title).font(.system(size: UI.body, weight: .semibold)).lineLimit(1)
                    Text(info.category).font(.system(size: UI.chip)).foregroundStyle(.secondary)
                }
            }
            Text(info.detail).font(.system(size: UI.caption))
                .fixedSize(horizontal: false, vertical: true)
            if !info.path.isEmpty {
                Text(info.path).font(.system(size: UI.chip, design: .monospaced))
                    .foregroundStyle(.tertiary).lineLimit(2).truncationMode(.middle)
                    .textSelection(.enabled)
            }
            if count > 1 {
                Text("\(count) processes grouped under this app").font(.system(size: UI.chip)).foregroundStyle(.secondary)
            }
            Divider()
            Button {
                if let url = ProcessCatalog.lookupURL(info.title) { NSWorkspace.shared.open(url) }
            } label: {
                Label("Look it up on the web", systemImage: "magnifyingglass").font(.system(size: UI.caption))
            }
            .buttonStyle(.glass)
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
    }
}

private struct BigChildRow: View {
    var proc: ProcSample
    let monitor: Monitor
    var accent: Color
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 9) {
                Text(Grouping.label(proc)).font(.system(size: UI.caption)).foregroundStyle(.secondary).lineLimit(1)
                Text(verbatim: "\(proc.pid)").font(.system(size: UI.chip)).foregroundStyle(.tertiary).monospacedDigit()
                if monitor.isThrottledByUs(proc.pid) {
                    Pill(text: monitor.origin(proc.pid) == .auto ? "auto-slowed" : "slowed", tone: .accent, accent: accent)
                } else if proc.priority <= Sampler.bgBand {
                    Pill(text: "bg (self)", tone: .neutral, accent: accent)
                }
            }
            .padding(.leading, 60).frame(maxWidth: .infinity, alignment: .leading)

            CPUCell(pct: proc.cpuPct, accent: accent, small: true).frame(width: CGFloat(monitor.cpuColumnWidth), alignment: .trailing)
            Text(fmtBytes(proc.rss)).font(.system(size: UI.caption)).monospacedDigit().foregroundStyle(.secondary)
                .frame(width: CGFloat(monitor.memoryColumnWidth), alignment: .trailing)
            CPUCell(pct: proc.gpuPct, accent: accent, small: true).frame(width: CGFloat(monitor.gpuColumnWidth), alignment: .trailing)
            Spacer().frame(width: CGFloat(monitor.priorityColumnWidth) + 22)
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                if monitor.isThrottledByUs(proc.pid) {
                    Button("Restore") { monitor.restore(pids: [proc.pid]) }
                        .buttonStyle(.glass).font(.system(size: UI.chip))
                } else if monitor.isProtected(proc) {
                    glyph("lock", UI.chip).foregroundStyle(.tertiary)
                } else {
                    Button("Slow") { monitor.throttle(pids: [proc.pid], origin: .manual, manual: true) }
                        .buttonStyle(.glass).font(.system(size: UI.chip))
                }
                if monitor.isQuittable(proc) {
                    QuitMenu(title: proc.name, glyphSize: UI.caption) {
                        monitor.quit(pid: proc.pid, mode: $0)
                    }
                    .opacity(hovering ? 1 : 0.55)
                }
            }
            .frame(width: UI.actionsWidth, alignment: .trailing)
        }
        .padding(.horizontal, 22).frame(height: 36)
        .background(hovering ? Color.primary.opacity(0.05) : Color.primary.opacity(0.02))
        .onHover { hovering = $0 }
        .help(childTooltip)
    }

    private var childTooltip: String {
        let i = ProcessCatalog.describe(label: Grouping.label(proc), path: proc.path)
        return "\(i.title)\n\(i.detail)\nPID \(proc.pid)"
    }
}

/// Quit / Force Quit, in one place because the wording is the feature.
///
/// Every row that can end something uses this — an app row, a helper inside it, a
/// browser renderer — so the promise made in the confirmation is identical
/// wherever it is made, and the two rungs can't drift into sounding alike. It
/// lives behind a menu for the same reason a cap does, and more so: a cap is
/// released, a throttle is restored, and this one has no way back.
struct QuitMenu: View {
    /// What the items and the dialog name — an app, or one process inside it.
    let title: String
    /// Non-nil when it can't be quit: the menu says why instead of offering it.
    var refusal: String?
    /// How many processes a force quit would take with it.
    var count: Int = 1
    var glyphSize: CGFloat = UI.body
    let action: (Quit.Mode) -> Void

    var body: some View {
        Menu {
            Button("Quit \(title)…") { confirm(.ask) }
            Button("Force Quit \(title)…", role: .destructive) { confirm(.force) }
            if let refusal {
                Divider()
                Text("Can't quit — \(refusal)")
            }
        } label: {
            glyph("power", glyphSize).foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(refusal != nil)
        .help(refusal.map { "Can't quit \(title) — \($0)" }
              ?? "Quit asks \(title) to close, so it can save first. Force Quit ends it immediately and unsaved work is lost. Neither is undone by Restore.")
    }

    /// An NSAlert rather than a SwiftUI `confirmationDialog`, because this control
    /// also lives in the menu-bar popover: that panel closes the moment it stops
    /// being key, and a dialog anchored to it goes with it — leaving a destructive
    /// action one unconfirmed click away. An app-modal alert is its own window and
    /// outlives the thing that opened it.
    private func confirm(_ mode: Quit.Mode) {
        Self.confirm(title: title, count: count, mode: mode, action: action)
    }

    static func confirm(title: String, count: Int, mode: Quit.Mode, action: (Quit.Mode) -> Void) {
        let alert = NSAlert()
        alert.alertStyle = mode == .force ? .critical : .warning
        alert.messageText = mode == .force ? "Force quit \(title)?" : "Quit \(title)?"
        alert.informativeText = mode == .force
            ? """
              \(count == 1 ? "The process is" : "All \(count) of its processes are") killed immediately. \
              Unsaved work is lost, nothing gets a chance to close its files, and no Restore brings it back.
              """
            : """
              \(title) is asked to quit the same way the Dock asks it. It can put a save prompt on screen \
              first, and it can decline — if it's still running afterwards, Force Quit ends it outright.
              """
        alert.addButton(withTitle: mode.verb)
        alert.buttons.first?.hasDestructiveAction = mode == .force
        alert.addButton(withTitle: "Cancel")
        if mode == .force {
            // Return must never kill anything: on the destructive rung the safe
            // answer takes the default key, and Escape already belongs to Cancel.
            alert.buttons[0].keyEquivalent = ""
            alert.buttons[1].keyEquivalent = "\r"
        }

        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { action(mode) }
    }
}

/// `QuitMenu` for the menu-bar popover: the same glyph, items, wording and
/// confirmations, with the native menu built when the glyph is clicked.
///
/// A SwiftUI `Menu` is a live `NSPopUpButton`. The popover's lazy list
/// re-sorts by CPU every refresh, so rows keep entering and leaving the part
/// it keeps built, and each time it constructed a new pop-up button for the
/// row — profiled, the largest single cost of an open menu. Here a row holds a
/// plain glyph; the `NSMenu` exists only between the click and the choice.
/// The menu opens at the click rather than hanging off the control's edge.
struct QuitGlyphMenu: View {
    let title: String
    var refusal: String?
    var count: Int = 1
    let action: (Quit.Mode) -> Void

    /// Matches what the pop-up drew, measured against it in the popover: the
    /// symbol at the regular control size (13 pt), in the control text colour
    /// (it ignored the label's own style), 3 pt in from the leading edge of a
    /// 21 pt control that is clickable across its whole width. A refused quit
    /// draws dimmed, as a disabled pop-up did, and still shows its tooltip.
    var body: some View {
        Button(action: showMenu) {
            glyph("power", 13)
                .foregroundStyle(refusal == nil ? HierarchicalShapeStyle.primary : .tertiary)
                .padding(.leading, 3)
                .frame(width: 21, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(refusal.map { "Can't quit \(title) — \($0)" }
              ?? "Quit asks \(title) to close, so it can save first. Force Quit ends it immediately and unsaved work is lost. Neither is undone by Restore.")
    }

    private func showMenu() {
        guard refusal == nil else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let title = title, count = count, action = action
        // Each item carries its own handler (`representedObject` holds it), so
        // the handler lives exactly as long as the menu does.
        func item(_ label: String, _ mode: Quit.Mode) -> NSMenuItem {
            let handler = QuitMenuItemHandler {
                QuitMenu.confirm(title: title, count: count, mode: mode, action: action)
            }
            let i = NSMenuItem(title: label, action: #selector(QuitMenuItemHandler.fire), keyEquivalent: "")
            i.target = handler
            i.representedObject = handler
            return i
        }
        menu.addItem(item("Quit \(title)…", .ask))
        menu.addItem(item("Force Quit \(title)…", .force))
        if let refusal {
            menu.addItem(.separator())
            let why = NSMenuItem(title: "Can't quit — \(refusal)", action: nil, keyEquivalent: "")
            why.isEnabled = false
            menu.addItem(why)
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
}

@MainActor
private final class QuitMenuItemHandler: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire() { run() }
}

private struct CPUCell: View {
    var pct: Double
    var accent: Color
    var small = false
    var body: some View {
        HStack(spacing: 10) {
            Spacer(minLength: 0)
            Text(String(format: "%.1f%%", pct))
                .font(.system(size: small ? UI.caption : UI.num)).monospacedDigit()
                .lineLimit(1)
            Capsule().fill(.quaternary).frame(width: 78, height: 5)
                .overlay(alignment: .leading) {
                    Capsule().fill(pct > 85 ? Color.red : pct > 50 ? Color.orange : accent)
                        .frame(width: max(pct > 0.5 ? 3 : 0, min(1, pct / 100) * 78), height: 5)
                }
        }
    }
}

/// The disclosure triangle, and the reason it needs its own view.
///
/// A `.plain` Button hit-tests only the pixels its label actually paints. The
/// first version wrapped an 11pt chevron in a 14pt frame with no contentShape,
/// so the clickable region was the glyph's own ~2pt stroke: every click landing
/// in the surrounding transparency did nothing, and expanding a row routinely
/// took two or three attempts.
///
/// The glyph stays 11pt — this is not a visual change. The *target* becomes a
/// full-row-height rectangle, and it keeps the same 14pt width so no other
/// column shifts. Hover tints it so the affordance is visible before the click.
private struct DisclosureChevron: View {
    var expanded: Bool
    var accent: Color
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            glyph("chevron.right", 11)
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .foregroundStyle(hovering ? AnyShapeStyle(accent) : AnyShapeStyle(.secondary))
                .frame(width: 14, height: UI.rowHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.14), value: expanded)
        .accessibilityLabel(expanded ? "Collapse" : "Expand")
        .help(expanded ? "Collapse — or click the row" : "Expand — or click the row")
    }
}

/// The window's primary action.
///
/// `.glassProminent` paints its own specular rim, and on a dark window that rim
/// lands as a desaturated grey outline a shade off the blue fill — a border
/// nobody chose, and one `.focusEffectDisabled()` does not remove because it is
/// not the focus ring. Here the fill, the edge and the glow are all struck from
/// the same accent, so the edge reads as the button's own light instead of a
/// frame around it: a hairline highlight on top, an accent shadow beneath.
private struct ProminentAction: ButtonStyle {
    var accent: Color
    var accent2: Color

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        configuration.label
            .foregroundStyle(.white)
            .background(LinearGradient(colors: [accent2, accent],
                                       startPoint: .top, endPoint: .bottom), in: shape)
            .overlay(shape.strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5))
            .shadow(color: accent.opacity(0.38), radius: 9, y: 3)
            .brightness(configuration.isPressed ? -0.06 : 0)
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private enum Tone { case accent, green, neutral, warn }

private struct Pill: View {
    var text: String
    var tone: Tone = .neutral
    var accent: Color
    var body: some View {
        Text(text)
            .font(.system(size: UI.chip, weight: .semibold))
            .foregroundStyle(fg)
            .lineLimit(1)
            .padding(.horizontal, 9).padding(.vertical, 3)
            .background(bg, in: Capsule())
    }
    private var fg: Color {
        switch tone {
        case .accent: return accent
        case .green: return .green
        case .neutral: return .secondary
        // A cap suspends the app — it should not look like the same routine,
        // fully-reversible state that "slowed" does.
        case .warn: return .orange
        }
    }
    private var bg: some ShapeStyle {
        switch tone {
        case .accent: return AnyShapeStyle(accent.opacity(0.16))
        case .green: return AnyShapeStyle(Color.green.opacity(0.16))
        case .neutral: return AnyShapeStyle(.quaternary)
        case .warn: return AnyShapeStyle(Color.orange.opacity(0.18))
        }
    }
}

private struct SwapDiskInspector: View {
    @ObservedObject var monitor: Monitor
    var theme: AppTheme
    var onSortByMemory: () -> Void
    var onOpenCleanup: () -> Void

    @State private var isScanningAsys = false
    @State private var asysOutput: SystemIntegrations.AsysScanOutput?

    private var mem: MemoryStats { monitor.memory }
    private var disk: DiskStats { monitor.disk }
    private var diag: SwapDiskDiagnosis { monitor.swapDiskDiagnosis }
    private var hasDiskX: Bool { SystemIntegrations.diskXAppURL != nil }
    private var hasAsysApp: Bool { SystemIntegrations.asysAppURL != nil }
    private var hasAsysCLI: Bool { SystemIntegrations.findAsysCLI() != nil }

    private var healthTone: Tone {
        switch diag.diskHealth {
        case .healthy:  return diag.isHeadroomTight ? .warn : .green
        case .tight:    return .warn
        case .critical: return .warn
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                glyph("internaldrive", 15).foregroundStyle(.secondary)
                Text("Disk, Swap & VM Diagnostics")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Pill(text: diag.diskHealth.label, tone: healthTone, accent: theme.accent)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(diag.headline)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(diag.diskHealth == .critical ? .red : .primary)
                Text(diag.detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(diag.hint)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.accent)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))

            HStack(spacing: 8) {
                Button {
                    onOpenCleanup()
                } label: {
                    Label("Emergency Cleanup…", systemImage: "externaldrive.badge.minus")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(diag.diskHealth == .critical ? .red : (diag.diskHealth == .tight ? .orange : theme.accent))
                .controlSize(.regular)
                .help("Scan & safely reclaim developer/package caches with dry-run preview")
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("VOLUME · \(disk.volumeName.uppercased()) (\(disk.volumePath))")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                metricRow("Free (Immediate)", SystemStats.formatSize(disk.availableBytes))
                metricRow("Purgeable Delta", SystemStats.formatSize(disk.purgeableBytes))
                metricRow("Important-Usage Free", SystemStats.formatSize(disk.availableForImportantUsageBytes))
                metricRow("Total Capacity", "\(SystemStats.formatSize(disk.totalBytes)) (\(Int((disk.usedRatio * 100).rounded()))% used)")
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("SWAP & VM PRESSURE")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                    Spacer()
                    if mem.swapEncrypted {
                        Pill(text: "Encrypted", tone: .neutral, accent: theme.accent)
                    }
                    Pill(text: mem.swapActivity.label,
                         tone: mem.isThrashing ? .warn : .neutral,
                         accent: theme.accent)
                }
                metricRow("Swap Used / Total", SystemStats.formatSwapSummary(mem))
                metricRow("Compressed Memory", SystemStats.formatSize(mem.compressedBytes))
                metricRow("Memory Pressure", mem.pressure.capitalized)
                metricRow("Pageouts / Swapouts",
                          String(format: "%.1f/s · %.1f/s", mem.pageoutsPerSec, mem.swapoutsPerSec))
                if let ratio = diag.headroomRatio {
                    metricRow("Swap Headroom", String(format: "%.1f× swap free", ratio))
                }
            }

            let topMem = monitor.topMemoryGroups(limit: 3)
            if !topMem.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("TOP MEMORY CONSUMERS")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                        Spacer()
                        Button("Sort by Memory") { onSortByMemory() }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(theme.accent)
                    }
                    ForEach(topMem) { g in
                        HStack {
                            Text(g.name)
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                            Spacer()
                            Text(fmtBytes(g.mem))
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("DISK & SYSADMIN INTEGRATIONS")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)

                HStack(spacing: 8) {
                    Button {
                        SystemIntegrations.openDiskX()
                    } label: {
                        Label(hasDiskX ? "Open DiskX" : "Get DiskX", systemImage: "externaldrive.connected.to.line.below")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(hasDiskX
                          ? "Open DiskX to inspect large directories & disk maps"
                          : "DiskX not found — opens https://avantigroup.ai")

                    Button {
                        SystemIntegrations.openASYS()
                    } label: {
                        Label("Open ASYS", systemImage: "shield.lefthalf.filled")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!hasAsysApp)
                    .help(hasAsysApp
                          ? "Open AgenticSysadmin (ASYS)"
                          : "AgenticSysadmin.app not installed on this Mac")

                    if hasAsysCLI {
                        Button {
                            guard !isScanningAsys else { return }
                            isScanningAsys = true
                            Task {
                                let result = await SystemIntegrations.runAsysDevScan()
                                await MainActor.run {
                                    self.asysOutput = result
                                    self.isScanningAsys = false
                                }
                            }
                        } label: {
                            if isScanningAsys {
                                ProgressView().controlSize(.mini)
                            } else {
                                Label("Scan with ASYS", systemImage: "sparkle.magnifyingglass")
                                    .font(.system(size: 11, weight: .medium))
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isScanningAsys)
                        .help("Run read-only `asys dev-scan` to surface bloat & reclaimable folders")
                    }
                }

                if let out = asysOutput {
                    if let err = out.errorMessage {
                        Text(err)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    } else if out.findings.isEmpty {
                        Text("ASYS dev-scan: no large reclaimable dev bloat found.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(out.findings.prefix(5)) { f in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(f.path)
                                            .font(.system(size: 11, design: .monospaced))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Text("\(f.owner) · \(f.title)")
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Text(SystemStats.formatSize(f.reclaimableBytes))
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(theme.accent)
                                }
                            }
                        }
                        .padding(8)
                        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 430)
    }

    private func metricRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(.system(size: 12)).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.system(size: 12, weight: .medium)).monospacedDigit()
        }
    }
}
