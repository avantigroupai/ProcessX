import AppKit
import SwiftUI

// The menu-bar popover is read at a glance, so its whole type ramp and geometry
// scale up from the original compact base sizes by one factor. Bump `menuScale`
// to 2.0 for even larger text; every font, column width and padding follows.
private let menuScale: CGFloat = 1.7
private func ms(_ pt: CGFloat) -> CGFloat { (pt * menuScale).rounded() }

// Monochrome glyphs only — SF Symbols inherit the text colour, no coloured fills.
private extension Image {
    static func glyph(_ name: String) -> some View {
        Image(systemName: name).symbolRenderingMode(.monochrome)
    }
}

func fmtBytes(_ b: UInt64) -> String {
    let g = Double(b) / 1_073_741_824
    if g >= 1 { return String(format: g >= 10 ? "%.1f GB" : "%.2f GB", g) }
    return "\(b / 1_048_576) MB"
}

struct MenuContent: View {
    @ObservedObject var monitor: Monitor
    /// Build every row up front. Offscreen renders (PreviewRender, the
    /// self-cost raster bound) need it: a lazy stack materialises nothing
    /// without a window. The live popover leaves it off.
    var eager = false
    @State private var showDiskSwapDetails = false
    /// Natural height of each kind of row header, measured in this popover.
    @State private var rowHeights = MenuRowHeights()

    var body: some View {
        MenuColumn {
            header
            Divider()
            tiles
            if showDiskSwapDetails || monitor.disk.health != .healthy || monitor.swapDiskDiagnosis.isHeadroomTight || monitor.memory.isThrashing {
                Divider()
                diskSwapStrip
            }
            Divider()
            controls
            Divider()
            list
            Divider()
            footer
        }
        .frame(width: ms(520))
        // The popover is built only while it is open, so its lifetime *is* the
        // "someone is looking" signal — the monitor keeps publishing for as long
        // as this exists, even with the main window hidden behind everything.
        .onAppear { monitor.setMenuOpen(true) }
        .onDisappear { monitor.setMenuOpen(false) }
    }

    // The header, controls, footer and the strip's buttons are native controls
    // whose content changes only when the user does something. As parts of this
    // body they were rebuilt — new action closures, so new native-control
    // updates and a re-measure — on every refresh. As `Equatable` views given
    // only what they show, a refresh that changes numbers leaves them alone.
    private var header: some View {
        MenuHeader(capCount: monitor.caps.count, throttledCount: monitor.throttled.count, monitor: monitor)
            .equatable()
    }

    private var tiles: some View {
        HStack(spacing: 0) {
            Tile(icon: "cpu", label: "CPU",
                 value: monitor.menuBarTitle == "–" ? "–" : "\(String(format: "%.1f", monitor.totalCPU))%",
                 ratio: monitor.totalCPU / 100,
                 foot: "\(SystemStats.coreCount) cores")
            Divider().frame(height: ms(52))
            Tile(icon: "display", label: "GPU",
                 value: monitor.gpu.map { "\($0)%" } ?? "n/a",
                 ratio: Double(monitor.gpu ?? 0) / 100,
                 foot: "device")
            Divider().frame(height: ms(52))
            Tile(icon: "memorychip", label: "Memory",
                 value: fmtBytes(monitor.memory.used),
                 ratio: monitor.memory.total > 0 ? Double(monitor.memory.used) / Double(monitor.memory.total) : 0,
                 foot: monitor.memory.swapUsed > 0
                    ? "swap \(SystemStats.formatSize(monitor.memory.swapUsed))"
                    : (monitor.memory.pressure == "normal" ? "pressure normal" : "pressure \(monitor.memory.pressure)"),
                 alert: monitor.memory.pressure != "normal" || monitor.memory.isThrashing)
            Divider().frame(height: ms(52))
            Button {
                showDiskSwapDetails.toggle()
            } label: {
                Tile(icon: "internaldrive", label: "Disk",
                     value: SystemStats.formatSize(monitor.disk.availableBytes),
                     ratio: monitor.disk.usedRatio,
                     foot: monitor.disk.health == .healthy
                        ? "free · \(Int((monitor.disk.usedRatio * 100).rounded()))%"
                        : "\(monitor.disk.health.label.lowercased()) · \(Int((monitor.disk.usedRatio * 100).rounded()))%",
                     alert: monitor.disk.health != .healthy || monitor.swapDiskDiagnosis.isHeadroomTight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Click to toggle Swap & Disk performance diagnostics")
            Divider().frame(height: ms(52))
            Tile(icon: "tortoise", label: "Slowed",
                 value: "\(monitor.throttled.count)",
                 ratio: 0,
                 foot: monitor.throttled.isEmpty ? "none" : monitor.throttled.prefix(2).map(\.name).joined(separator: ", "))
        }
        .padding(.vertical, ms(8))
    }

    private var diskSwapStrip: some View {
        let diag = monitor.swapDiskDiagnosis
        let mem = monitor.memory
        let disk = monitor.disk
        return VStack(alignment: .leading, spacing: ms(3)) {
            HStack(spacing: ms(5)) {
                Image.glyph(diag.diskHealth == .healthy && !diag.isHeadroomTight && !mem.isThrashing
                            ? "checkmark.shield" : "exclamationmark.triangle")
                    .font(.system(size: ms(9)))
                    .foregroundStyle(diag.diskHealth == .critical ? Color.red : (diag.isHeadroomTight || mem.isThrashing ? Color.orange : Color.secondary))
                Text(diag.headline)
                    .font(.system(size: ms(10), weight: .semibold))
                Spacer()
                if mem.swapEncrypted {
                    Chip(text: "encrypted")
                }
                Chip(text: mem.swapActivity.label.lowercased())
            }
            Text("Swap \(SystemStats.formatSize(mem.swapUsed)) / \(SystemStats.formatSize(mem.swapTotal)) · Comp \(SystemStats.formatSize(mem.compressedBytes)) · \(String(format: "%.1f", mem.swapoutsPerSec))/s swapouts · Purgeable \(SystemStats.formatSize(disk.purgeableBytes))")
                .font(.system(size: ms(9)))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if diag.isHeadroomTight || mem.isThrashing || showDiskSwapDetails {
                Text(diag.hint)
                    .font(.system(size: ms(9)))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            StripButtons(health: diag.diskHealth,
                         diskXInstalled: SystemIntegrations.diskXAppURL != nil,
                         asysInstalled: SystemIntegrations.asysAppURL != nil,
                         monitor: monitor)
                .equatable()
                .padding(.top, ms(2))
        }
        .padding(.horizontal, ms(12)).padding(.vertical, ms(6))
        .background(Color.primary.opacity(0.03))
    }

    private var controls: some View {
        MenuControls(search: monitor.search, showSystem: monitor.showSystem, autoTame: monitor.autoTame,
                     notify: monitor.notifySlowProcesses, threshold: monitor.cpuThreshold, monitor: monitor)
            .equatable()
    }

    @ViewBuilder private var rows: some View {
        ForEach(monitor.visibleGroups.prefix(20)) { g in
            GroupRow(group: g, monitor: monitor, headerHeight: rowHeights.height(for: g))
            Divider().opacity(0.4)
        }
    }

    private var list: some View {
        ScrollView {
            // The 210-pt popover shows ~8 rows. Live, a lazy stack builds and lays
            // out only those (measured: building and diffing all of them was most
            // of what an open popover cost). Capped at 20 rows; the main window
            // keeps the full list. Offscreen renders ask for `eager`.
            if eager {
                VStack(spacing: 0) { rows }
            } else {
                LazyVStack(spacing: 0) { rows }
            }
        }
        // Fixed on both axes, inside a `MenuColumn`: when the popover window
        // re-measures the menu to size itself (every publish), this frame answers
        // with its own size and the question never reaches the rows.
        .frame(width: ms(520), height: ms(210))
        // The two rows that measure the real ones (see `MenuRowHeights`): laid out
        // like any row, never drawn. Offscreen renders skip them; their rows lay
        // out freely, as they always did.
        .background(alignment: .topLeading) {
            if !eager {
                MenuRowTemplates(monitor: monitor, heights: $rowHeights)
            }
        }
        // Same hold as the main window: the popover is smaller and the buttons
        // are closer together, so a row shifting under the cursor matters more.
        .onHover { monitor.hoverTable($0) }
    }

    private var footer: some View {
        MenuFooter(message: monitor.lastMessage).equatable()
    }
}

private struct Tile: View {
    var icon: String
    var label: String
    var value: String
    var ratio: Double
    var foot: String
    var alert: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: ms(3)) {
            HStack(spacing: ms(4)) {
                Image.glyph(icon).font(.system(size: ms(9))).foregroundStyle(.secondary)
                Text(label).font(.system(size: ms(10))).foregroundStyle(.secondary)
            }
            Text(value).font(.system(size: ms(17), weight: .semibold)).lineLimit(1).minimumScaleFactor(0.7)
            Meter(ratio: ratio).opacity(ratio > 0 ? 1 : 0)
            HStack(spacing: ms(3)) {
                if alert { Image.glyph("exclamationmark.triangle").font(.system(size: ms(8))) }
                Text(foot).font(.system(size: ms(9))).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, ms(10))
    }
}

struct GroupRow: View {
    var group: ProcGroup
    /// Plain reference, not `@ObservedObject` — same reason as the window's rows.
    /// Every `@Published` change on `Monitor` invalidates every observer, so a row
    /// that subscribes is asking to be told things its parent already reacted to.
    /// `MenuContent` above does the observing.
    let monitor: Monitor
    /// The header's measured natural height (see `MenuRowHeights`). nil lays the
    /// header out freely, which is how the templates that measure it are drawn.
    var headerHeight: CGFloat? = nil
    @State private var expanded = false
    @State private var hovering = false

    /// How many of this group's processes *we* put in the background band.
    private var ourThrottled: Int { group.throttledByUs }
    private var capRecord: CapRecord? { monitor.cap(forKey: group.key) }

    /// Menu-bar rows don't have room for a second Cap button. When Cap is
    /// refused because of a controlling terminal, the name carries the reason
    /// so the detached popover still explains it. Uncap stays a real button.
    private var menuCapHelp: String? {
        guard capRecord == nil,
              let why = monitor.capRefusal(group),
              ControllingTerminal.isTerminalRefusal(why) else { return nil }
        return "Cap is off for \(group.name) — \(why)"
    }

    var body: some View {
        MenuColumn {
            FixedHeight(height: headerHeight) { header }

            if expanded {
                if monitor.isBrowser(group) {
                    browserTabs
                } else {
                    ForEach(group.procs.sorted { $0.cpuPct > $1.cpuPct }.prefix(12), id: \.pid) { p in
                        ChildRow(proc: p, monitor: monitor)
                    }
                }
            }
        }
        .onChange(of: expanded) { _, now in
            if now, monitor.isBrowser(group) { monitor.refreshTabs(group.name) }
        }
    }

    private var header: some View {
        HStack(spacing: ms(7)) {
            Button {
                expanded.toggle()
            } label: {
                Image.glyph("chevron.right")
                    .font(.system(size: ms(8)))
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .foregroundStyle(.secondary)
                    .frame(width: ms(10))
            }
            .buttonStyle(.plain)
            .opacity(group.count > 1 ? 1 : 0)
            .disabled(group.count <= 1)

            Image.glyph(icon).font(.system(size: ms(10))).foregroundStyle(.secondary).frame(width: ms(12))
            if let help = menuCapHelp {
                Text(group.name).font(.system(size: ms(12), weight: .medium)).lineLimit(1)
                    .help(help)
                    .accessibilityLabel("\(group.name). \(help)")
            } else {
                Text(group.name).font(.system(size: ms(12), weight: .medium)).lineLimit(1)
            }
            if group.count > 1 {
                Text("×\(group.count)").font(.system(size: ms(10))).foregroundStyle(.secondary)
            }
            if monitor.model.isFront(group.key) { Chip(text: "active app") }
            // "slowed" means WE slowed it. The kernel band alone would light up
            // every browser's own backgrounded tabs and offer a dead Restore.
            if ourThrottled > 0 { Chip(text: ourThrottled == group.count ? "slowed" : "\(ourThrottled) slowed") }
            if let c = capRecord {
                let originTag = c.origin == "asys" ? " [asys]" : ""
                Chip(text: "capped \(Int(c.percent))%\(originTag)" + (c.paused ? " · paused" : ""))
            }

            Spacer(minLength: ms(4))
            Text(String(format: "%.1f%%", group.cpu))
                .font(.system(size: ms(11), design: .rounded)).monospacedDigit()
                .frame(width: ms(48), alignment: .trailing)
            Text(fmtBytes(group.mem))
                .font(.system(size: ms(11))).monospacedDigit().foregroundStyle(.secondary)
                .frame(width: ms(58), alignment: .trailing)
            actions.frame(width: ms(100), alignment: .trailing)
        }
        .padding(.horizontal, ms(12)).padding(.vertical, ms(5))
        .background(hovering ? Color.primary.opacity(0.05) : .clear)
        .onHover { hovering = $0 }
    }

    private var icon: String {
        switch group.kind {
        case .app: return "app"
        case .cli: return "terminal"
        case .daemon: return "gearshape"
        }
    }

    // Real browser tabs (name + jump), same source as the main window.
    @ViewBuilder private var browserTabs: some View {
        if monitor.tabsNotPermitted.contains(group.name) {
            HStack(spacing: ms(5)) {
                Image.glyph("lock.shield").font(.system(size: ms(9))).foregroundStyle(.secondary)
                Text("Allow control of \(group.name) to list tabs").font(.system(size: ms(10))).foregroundStyle(.secondary)
                Button("Settings…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                        NSWorkspace.shared.open(url)
                    }
                }.buttonStyle(.plain).font(.system(size: ms(9))).foregroundStyle(Color.accentColor)
                Spacer()
            }
            .padding(.leading, ms(34)).padding(.trailing, ms(12)).padding(.vertical, ms(4))
            .background(Color.primary.opacity(0.03))
        } else if let tabs = monitor.browserTabs[group.name] {
            if tabs.isEmpty {
                menuInfoRow("No open tabs")
            } else {
                ForEach(tabs) { tab in MenuTabRow(tab: tab, appName: group.name, monitor: monitor) }
            }
        } else {
            menuInfoRow("Reading tabs…")
        }
    }

    private func menuInfoRow(_ text: String) -> some View {
        Text(text).font(.system(size: ms(10))).foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, ms(34)).padding(.vertical, ms(4))
            .background(Color.primary.opacity(0.03))
    }

    private var actions: some View {
        RowActions(kind: MenuRowHeights.isProtected(group) ? .protected
                        : capRecord != nil ? .uncap
                        : ourThrottled > 0 ? .restore : .slow,
                   key: group.key, name: group.name, count: group.count,
                   quitRefusal: MenuRowHeights.isProtected(group) ? nil : monitor.quitRefusal(group),
                   monitor: monitor)
            .equatable()
    }
}

/// A row's buttons — Slow down / Restore / Uncap and the quit menu — as their
/// own view, compared only by what they show.
///
/// Both are native controls. As closures over the row's `group`, they were new
/// values on every refresh (each tick's copy of the group is a new value), so
/// SwiftUI updated and re-measured every button and pop-up in the list every
/// two seconds; profiled, that was the largest part of laying out an open
/// menu. Now a refresh that changes only the numbers leaves them alone.
///
/// The actions find the group by key when clicked, in `visibleGroups` — the
/// same list the row was drawn from — and go through the same `Monitor` calls
/// as before, which re-check every process's identity before acting. A group
/// that has gone from the list since it was drawn is left alone.
private struct RowActions: View, Equatable {
    enum Kind: Equatable { case protected, uncap, restore, slow }
    let kind: Kind
    let key: String
    let name: String
    let count: Int
    let quitRefusal: String?
    let monitor: Monitor

    static func == (a: RowActions, b: RowActions) -> Bool {
        a.kind == b.kind && a.key == b.key && a.name == b.name && a.count == b.count
            && a.quitRefusal == b.quitRefusal && a.monitor === b.monitor
    }

    private func onCurrent(_ act: (ProcGroup) -> Void) {
        if let g = monitor.visibleGroups.first(where: { $0.key == key }) { act(g) }
    }

    var body: some View {
        if kind == .protected {
            HStack(spacing: ms(3)) {
                Image.glyph("lock").font(.system(size: ms(9)))
                Text("protected").font(.system(size: ms(9)))
            }
            .foregroundStyle(.tertiary)
            .help("Protected — slowing this would hurt system stability")
        } else {
            HStack(spacing: ms(5)) {
                switch kind {
                case .uncap:
                    // Caps are set from the main window; the menu only releases one.
                    Button("Uncap") { onCurrent { monitor.clearCap($0) } }
                        .buttonStyle(.bordered).controlSize(.regular).font(.system(size: ms(10)))
                        .help("Stop suspending \(name) — it runs at full speed again")
                case .restore:
                    Button("Restore") { onCurrent { monitor.restoreGroup($0) } }
                        .buttonStyle(.bordered).controlSize(.regular).font(.system(size: ms(10)))
                default:
                    Button("Slow down") { onCurrent { monitor.throttleGroup($0) } }
                        .buttonStyle(.bordered).controlSize(.regular).font(.system(size: ms(10)))
                }
                // Quitting from the menu bar, without raising the window: the same
                // control and the same confirmations as the table, just smaller.
                QuitGlyphMenu(title: name, refusal: quitRefusal, count: count) { mode in
                    onCurrent { monitor.quitGroup($0, mode: mode) }
                }
            }
        }
    }
}

private struct MenuTabRow: View {
    var tab: BrowserTab
    var appName: String
    let monitor: Monitor
    @State private var hovering = false

    var body: some View {
        HStack(spacing: ms(6)) {
            Image.glyph("globe").font(.system(size: ms(10))).foregroundStyle(.secondary)
            Text(tab.title.isEmpty ? "Untitled" : tab.title).font(.system(size: ms(11))).lineLimit(1)
            if tab.active { Chip(text: "frontmost") }
            Spacer(minLength: ms(4))
            Button { monitor.jumpToTab(tab, appName: appName) } label: {
                Label("Jump", systemImage: "arrow.up.forward")
            }
            .buttonStyle(.bordered).controlSize(.regular).font(.system(size: ms(10)))
            .opacity(hovering ? 1 : 0.35)
        }
        .padding(.leading, ms(34)).padding(.trailing, ms(12)).padding(.vertical, ms(4))
        .contentShape(Rectangle())
        .background(hovering ? Color.primary.opacity(0.06) : Color.primary.opacity(0.03))
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) { monitor.jumpToTab(tab, appName: appName) }
        .help("Double-click to switch to this tab")
    }
}

private struct ChildRow: View {
    var proc: ProcSample
    let monitor: Monitor

    var body: some View {
        HStack(spacing: ms(7)) {
            Text(Grouping.label(proc)).font(.system(size: ms(11))).foregroundStyle(.secondary).lineLimit(1)
            Text(verbatim: "\(proc.pid)").font(.system(size: ms(9))).foregroundStyle(.tertiary).monospacedDigit()
            if monitor.isThrottledByUs(proc.pid) {
                Chip(text: monitor.origin(proc.pid) == .auto ? "auto-slowed" : "slowed")
            } else if proc.priority <= Sampler.bgBand {
                // Informational: it's in the band, but it put itself there.
                Chip(text: "bg (self)")
            }
            Spacer(minLength: ms(4))
            Text(String(format: "%.1f%%", proc.cpuPct))
                .font(.system(size: ms(10), design: .rounded)).monospacedDigit()
                .frame(width: ms(44), alignment: .trailing)
            Text(fmtBytes(proc.rss))
                .font(.system(size: ms(10))).monospacedDigit().foregroundStyle(.secondary)
                .frame(width: ms(54), alignment: .trailing)
            Group {
                if monitor.isThrottledByUs(proc.pid) {
                    Button("Restore") { monitor.restore(pids: [proc.pid]) }
                        .buttonStyle(.bordered).controlSize(.regular).font(.system(size: ms(10)))
                } else {
                    Button("Slow") { monitor.throttle(pids: [proc.pid], origin: .manual, manual: true) }
                        .buttonStyle(.bordered).controlSize(.regular).font(.system(size: ms(10)))
                }
            }
            .frame(width: ms(78), alignment: .trailing)
        }
        .padding(.leading, ms(34)).padding(.trailing, ms(12)).padding(.vertical, ms(3))
        .background(Color.primary.opacity(0.03))
    }
}

/// Drawn rather than using a linear ProgressView: exact control over the severity
/// colour, and it renders in every context (an NSView-backed bar does not).
private struct Meter: View {
    var ratio: Double
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(ratio > 0.85 ? Color.red : ratio > 0.6 ? Color.orange : Color.accentColor)
                    .frame(width: max(0, min(1, ratio)) * geo.size.width)
            }
        }
        .frame(height: ms(3))
    }
}

private struct Chip: View {
    var text: String
    var body: some View {
        Text(text)
            .font(.system(size: ms(8), weight: .semibold))
            .padding(.horizontal, ms(5)).padding(.vertical, ms(1))
            .background(.quaternary, in: Capsule())
    }
}

/// The popover's vertical stack: each child gets the full column width and sits
/// at the column's leading edge, one after another, with no spacing. For
/// children that fill their width (every row and section here does), this lays
/// out exactly as `VStack(alignment: .leading, spacing: 0)`. A divider inside
/// it draws horizontally, as it does outside any stack.
///
/// It exists for what it does not do. A `VStack` asks every child for its
/// alignment guide while it is being measured, and a `.frame` hands that
/// question to its content, so a fixed-size scroll view still measured every
/// row it could show. The popover window re-measures the whole menu to size
/// itself after each refresh (SwiftUI once, AppKit's window layout again), so
/// that was paid two or three times every two seconds: profiled, it was the
/// largest single cost of an open menu. This layout asks its children for
/// sizes only, places them by their top-leading corner, and reports no
/// alignment guides of its own, so a fixed-size child is never looked inside
/// until it is actually placed.
struct MenuColumn: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width
            ?? subviews.reduce(0) { max($0, $1.sizeThatFits(.unspecified).width) }
        let child = ProposedViewSize(width: width, height: nil)
        let height = subviews.reduce(0) { $0 + $1.sizeThatFits(child).height }
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let child = ProposedViewSize(width: bounds.width, height: nil)
        var y = bounds.minY
        for s in subviews {
            let h = s.sizeThatFits(child).height
            s.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading,
                    proposal: ProposedViewSize(width: bounds.width, height: h))
            y += h
        }
    }

    func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout ()) -> CGFloat? { nil }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout ()) -> CGFloat? { nil }
}

/// Lays its one child out at a given height without measuring it first, and
/// gives no alignment guides. With `height` nil it is a plain pass-through that
/// sizes to the child.
///
/// A row of the popover list is re-measured by the lazy stack every refresh
/// (to estimate the scroll content), and measuring a row means laying out its
/// whole header — name, counts, chips, buttons — for an answer that never
/// changes: every header of one kind is exactly as tall as every other. With
/// the height known, that query costs nothing, and the header is laid out only
/// when it is placed.
struct FixedHeight: Layout {
    var height: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let height else {
            return subviews.first?.sizeThatFits(proposal) ?? .zero
        }
        let width = proposal.width ?? subviews.first?.sizeThatFits(.unspecified).width ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for s in subviews {
            s.place(at: bounds.origin, anchor: .topLeading,
                    proposal: ProposedViewSize(width: bounds.width, height: height ?? bounds.height))
        }
    }

    func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout ()) -> CGFloat? { nil }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout ()) -> CGFloat? { nil }
}

/// How tall a popover row header is, by kind: one with action buttons, and a
/// protected one with a padlock instead. Heights are *measured*, from real
/// `GroupRow`s laid out in the popover itself (`MenuRowTemplates`), so they
/// follow the fonts, control sizes and environment the rows actually get; no
/// number is assumed. Everything in a header is a single line or a fixed-size
/// control, so within a kind the height does not depend on the content — the
/// self-test checks that across names, chips, counts and button states. Until
/// the first measurement lands, rows lay out freely.
struct MenuRowHeights: Equatable {
    var actionable: CGFloat?
    var protected: CGFloat?

    static func isProtected(_ g: ProcGroup) -> Bool { g.isCritical || !g.actionable }

    func height(for g: ProcGroup) -> CGFloat? {
        Self.isProtected(g) ? protected : actionable
    }

    /// The groups the templates show. Chosen to put everything a header can hold
    /// on screen at once: a count (so the chevron and "×2"), a chip, and the
    /// widest action (Restore plus the quit menu) or the padlock.
    static func sample(protected: Bool) -> ProcGroup {
        let p = ProcSample(pid: 0, ppid: 0, uid: 0, name: "", path: "", rss: 0, priority: 0, cpuPct: 0)
        return ProcGroup(key: "\u{1}processx-row-template-\(protected)", name: "Templategy", kind: .app,
                         procs: [p, p], isSystem: false, isCritical: protected, throttledByUs: 1)
    }
}

/// The two measuring rows. Their inputs never change, so SwiftUI lays them out
/// once, not on every refresh.
private struct MenuRowTemplates: View {
    let monitor: Monitor
    @Binding var heights: MenuRowHeights

    private static let actionableSample = MenuRowHeights.sample(protected: false)
    private static let protectedSample = MenuRowHeights.sample(protected: true)

    var body: some View {
        MenuColumn {
            GroupRow(group: Self.actionableSample, monitor: monitor)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heights.actionable = $0 }
            GroupRow(group: Self.protectedSample, monitor: monitor)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heights.protected = $0 }
        }
        .hidden()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - the popover's native controls, compared by what they show

private struct MenuHeader: View, Equatable {
    let capCount: Int
    let throttledCount: Int
    let monitor: Monitor

    static func == (a: MenuHeader, b: MenuHeader) -> Bool {
        a.capCount == b.capCount && a.throttledCount == b.throttledCount && a.monitor === b.monitor
    }

    var body: some View {
        HStack(spacing: ms(8)) {
            Image.glyph("waveform.path.ecg").font(.system(size: ms(14)))
            Text("ProcessX").font(.system(size: ms(14), weight: .semibold))
            Spacer()
            // A cap suspends processes, so releasing one must always be reachable
            // from the menu bar — without needing to raise the main window.
            if capCount > 0 {
                Button {
                    monitor.clearAllCaps()
                } label: {
                    Label("Release caps (\(capCount))", systemImage: "speedometer")
                }
                .buttonStyle(.bordered).controlSize(.large).font(.system(size: ms(11)))
                .help("Remove every hard CPU cap — capped apps stop being suspended.")
            }
            if throttledCount > 0 {
                Button {
                    monitor.restoreAll()
                } label: {
                    Label("Restore all (\(throttledCount))", systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(.bordered).controlSize(.large).font(.system(size: ms(11)))
            }
            Button {
                monitor.quickFast()
            } label: {
                Label("QuickFast", systemImage: "bolt.fill").symbolRenderingMode(.monochrome)
            }
            .buttonStyle(.borderedProminent).controlSize(.large).font(.system(size: ms(12), weight: .semibold))
            .help("Slow background hogs (Claude Desktop/Code, Cowork, other high-CPU background work) so the system stays snappy. Never touches the app you're using, protected system processes, or media/call apps. Fully reversible.")
        }
        .padding(.horizontal, ms(12)).padding(.vertical, ms(10))
    }
}

private struct StripButtons: View, Equatable {
    let health: DiskHealth
    let diskXInstalled: Bool
    let asysInstalled: Bool
    let monitor: Monitor

    static func == (a: StripButtons, b: StripButtons) -> Bool {
        a.health == b.health && a.diskXInstalled == b.diskXInstalled
            && a.asysInstalled == b.asysInstalled && a.monitor === b.monitor
    }

    var body: some View {
        HStack(spacing: ms(6)) {
            Button {
                monitor.showDiskCleanupSheet = true
                NSApp.activate(ignoringOtherApps: true)
                NSApp.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
            } label: {
                Label("Emergency Cleanup", systemImage: "externaldrive.badge.minus")
                    .font(.system(size: ms(9), weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(health == .critical ? .red : (health == .tight ? .orange : .accentColor))
            .controlSize(.small)

            Button {
                SystemIntegrations.openDiskX()
            } label: {
                Label(diskXInstalled ? "Open DiskX" : "Get DiskX",
                      systemImage: "externaldrive.connected.to.line.below")
                    .font(.system(size: ms(9), weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                SystemIntegrations.openASYS()
            } label: {
                Label("Open ASYS", systemImage: "shield.lefthalf.filled")
                    .font(.system(size: ms(9), weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!asysInstalled)

            Spacer()
        }
    }
}

/// The filter field and the three toggles. The bindings write straight to the
/// monitor, which publishes, which rebuilds this with the new values.
private struct MenuControls: View, Equatable {
    let search: String
    let showSystem: Bool
    let autoTame: Bool
    let notify: Bool
    let threshold: Double
    let monitor: Monitor

    static func == (a: MenuControls, b: MenuControls) -> Bool {
        a.search == b.search && a.showSystem == b.showSystem && a.autoTame == b.autoTame
            && a.notify == b.notify && a.threshold == b.threshold && a.monitor === b.monitor
    }

    var body: some View {
        let m = monitor
        HStack(spacing: ms(10)) {
            HStack(spacing: ms(5)) {
                Image.glyph("magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter…", text: Binding(get: { m.search }, set: { m.search = $0 }))
                    .textFieldStyle(.plain)
            }
            .padding(.horizontal, ms(7)).padding(.vertical, ms(3))
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: ms(6)))
            Toggle("System", isOn: Binding(get: { m.showSystem }, set: { m.showSystem = $0 }))
                .toggleStyle(.checkbox)
            Toggle("Auto-tame", isOn: Binding(get: { m.autoTame }, set: { m.autoTame = $0 }))
                .toggleStyle(.checkbox)
                .help("Automatically slow any background process that stays above \(Int(threshold))% of a core for ~6s (e.g. a greedy ffmpeg encode). Bringing it to the front restores it instantly.")
            Toggle("Notify on hogs", isOn: Binding(get: { m.notifySlowProcesses }, set: { m.notifySlowProcesses = $0 }))
                .toggleStyle(.checkbox)
                .help("When a background process stays above \(Int(threshold))% of a core, send a notification offering to Cap or Slow Down it — with the difference explained right there. On by default.")
        }
        .font(.system(size: ms(11)))
        .padding(.horizontal, ms(12)).padding(.vertical, ms(7))
    }
}

private struct MenuFooter: View, Equatable {
    let message: String?

    var body: some View {
        HStack {
            Text(message ?? "Slowing uses the macOS background band — reversible, no admin rights.")
                .font(.system(size: ms(10))).foregroundStyle(.secondary)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Quit") { NSApplication.shared.terminate(nil) }
                .buttonStyle(.plain).font(.system(size: ms(10))).foregroundStyle(.secondary)
        }
        .padding(.horizontal, ms(12)).padding(.vertical, ms(7))
    }
}
