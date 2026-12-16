import AppKit
import Foundation
import SwiftUI

/// `ProcessX --render <path.png>` — renders the real menu content with real live
/// data to a PNG, so the layout can be inspected without a display session.
/// Materials/vibrancy don't rasterise here, but layout, text and structure do.
@MainActor
enum PreviewRender {
    /// `width` matters now that the table is responsive: the name column takes
    /// whatever the fixed columns leave over, so "does this layout work" is a
    /// question you can only ask at a specific width. Defaults to the window's
    /// 1140pt minimum — the tightest case.
    static func run(to path: String, dark: Bool, rowsOnly: Bool = false, window: Bool = false,
                    expandBrowser: Bool = false, width: CGFloat = 1140) {
        let monitor = Monitor()
        monitor.tick()                          // establish the CPU baseline
        Thread.sleep(forTimeInterval: 1.2)
        monitor.tick()                          // real interval data

        // Give the sparklines a couple of points of history to draw.
        for _ in 0..<3 { Thread.sleep(forTimeInterval: 0.35); monitor.tick() }

        // The tab list arrives over Apple Events, and nothing in a headless render
        // triggers the fetch the way expanding a row does. Ask first, then wait —
        // otherwise the browser section renders as "Reading tabs…".
        let browser = monitor.visibleGroups.first { monitor.isBrowser($0) }
        if expandBrowser, let browser {
            monitor.refreshTabs(browser.name)
            // Enumerating tabs is one synchronous Apple Event across every window,
            // so it scales with the browser, not with the machine: a Chrome with a
            // hundred-odd tabs takes well over the five seconds this first waited,
            // and the render silently came out saying "Reading tabs…".
            for _ in 0..<120 where monitor.browserTabs[browser.name] == nil
                && !monitor.tabsNotPermitted.contains(browser.name) {
                RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            }
            if monitor.browserTabs[browser.name] == nil {
                print("note: \(browser.name) tabs did not arrive in 30s — rendering without them")
            }
        }

        let inner: AnyView
        if window {
            inner = AnyView(MainWindow(monitor: monitor).frame(width: width, height: 800))
        } else if rowsOnly {
            // Rows on their own have no MainWindow above them to measure the
            // window, so tell the monitor the width directly — otherwise the
            // columns size themselves against the 1140pt default and a
            // --width render silently shows the wrong layout.
            monitor.tableRowWidth = Double(width)
            inner = AnyView(VStack(spacing: 0) {
                // With --expand, lead with the browser: it's the row whose
                // expansion is worth looking at.
                ForEach(expandBrowser ? [browser].compactMap { $0 }
                                      : Array(monitor.visibleGroups.prefix(10))) { g in
                    BigGroupRow(group: g, monitor: monitor, accent: monitor.theme.accent,
                                startExpanded: expandBrowser)
                    Divider().opacity(0.4)
                }
            }.frame(width: width))
        } else {
            inner = AnyView(MenuContent(monitor: monitor, eager: true))
        }

        let view = AnyView(
            inner
                .environment(\.colorScheme, dark ? .dark : .light)
                .background(dark ? Color(white: 0.12) : Color(white: 0.96))
        )

        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let image = renderer.nsImage,
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            print("render failed")
            exit(1)
        }
        do {
            try png.write(to: URL(fileURLWithPath: path))
            print("rendered \(Int(image.size.width))x\(Int(image.size.height)) -> \(path)")
            print("groups shown: \(monitor.visibleGroups.count), cpu: \(monitor.menuBarTitle)")
        } catch {
            print("write failed: \(error)")
            exit(1)
        }
        exit(0)
    }
}
