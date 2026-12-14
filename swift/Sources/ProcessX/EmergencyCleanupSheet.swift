import SwiftUI

struct EmergencyCleanupSheet: View {
    @ObservedObject var monitor: Monitor
    var theme: AppTheme
    @Environment(\.dismiss) private var dismiss

    private enum Phase {
        case scanning
        case preview
        case confirming
        case cleaning
        case completed(DiskCleanupEngine.ExecutionResult)
    }

    @State private var phase: Phase = .scanning
    @State private var scanResult: DiskCleanupEngine.ScanResult?
    @State private var items: [DiskCleanupEngine.ScanItem] = []

    private var selectedBytes: UInt64 {
        items.filter(\.isEnabled).reduce(0) { $0 + $1.reclaimableBytes }
    }

    private var selectedFiles: Int {
        items.filter(\.isEnabled).reduce(0) { $0 + $1.fileCount }
    }

    private var selectedCount: Int {
        items.filter(\.isEnabled).count
    }

    private var activeWarnings: [String] {
        items.compactMap(\.activeGuardWarning)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            Divider()

            switch phase {
            case .scanning:
                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.regular)
                    Text("Scanning developer & package caches…")
                        .font(.system(size: 13, weight: .medium))
                    Text("Dry-run measurement off the main thread. Nothing is deleted yet.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 240)

            case .preview:
                previewBody

            case .confirming:
                confirmationBody

            case .cleaning:
                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.regular)
                    Text("Cleaning selected caches…")
                        .font(.system(size: 13, weight: .medium))
                    Text("Refreshing live disk telemetry when done.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 240)

            case .completed(let result):
                completedBody(result)
            }
        }
        .padding(18)
        .frame(width: 560)
        .task {
            await runScan()
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "externaldrive.badge.minus")
                .symbolRenderingMode(.monochrome)
                .font(.system(size: 18))
                .foregroundStyle(monitor.disk.health == .critical ? .red : (monitor.disk.health == .tight ? .orange : theme.accent))
            VStack(alignment: .leading, spacing: 2) {
                Text("Emergency Disk Cleanup")
                    .font(.system(size: 15, weight: .semibold))
                Text("Free now: \(SystemStats.formatSize(monitor.disk.availableBytes)) · \(monitor.disk.health.label)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Close") { dismiss() }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
    }

    private var previewBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let builds = scanResult?.activeBuilds, builds.anyActive {
                HStack(spacing: 8) {
                    Image(systemName: "hammer.fill")
                        .symbolRenderingMode(.monochrome)
                        .foregroundStyle(.orange)
                    Text("Active build guard engaged: \( (builds.rustProcesses + builds.xcodeProcesses).joined(separator: ", ") ).")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.primary)
                }
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach($items) { $item in
                        categoryRow($item)
                    }
                }
            }
            .frame(maxHeight: 290)

            Text("Protected: AI session logs (.claude, .codex, .grok, orca), source repos, Documents, Desktop, .env, Keychains & .ssh are strictly excluded.")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)

            Divider()

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Selected: \(DiskCleanupEngine.formatByteTally(selectedBytes))")
                        .font(.system(size: 13, weight: .semibold))
                        .monospacedDigit()
                    Text("\(selectedFiles) files across \(selectedCount) categories")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Rescan") {
                    phase = .scanning
                    Task { await runScan() }
                }
                .buttonStyle(.bordered)
                Button("Review & Clean…") {
                    phase = .confirming
                }
                .buttonStyle(.borderedProminent)
                .tint(monitor.disk.health == .critical ? .red : theme.accent)
                .disabled(selectedCount == 0)
            }
        }
    }

    private func categoryRow(_ item: Binding<DiskCleanupEngine.ScanItem>) -> some View {
        let val = item.wrappedValue
        let canToggle = val.category == .dockerPrune ? val.dockerAvailable : val.isAvailable
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 10) {
                Toggle("", isOn: item.isEnabled)
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .disabled(!canToggle)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(val.title)
                            .font(.system(size: 12, weight: .semibold))
                        if val.isOptInByDefault {
                            Text("OPT-IN")
                                .font(.system(size: 9, weight: .semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.quaternary, in: Capsule())
                        }
                    }
                    Text(val.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    if !val.paths.isEmpty {
                        Text(val.paths.joined(separator: " · "))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .lineLimit(2)
                    }
                    if let warn = val.activeGuardWarning {
                        Text(warn)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.orange)
                    }
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 2) {
                    if val.category == .dockerPrune {
                        Text(val.dockerAvailable ? "Ready" : "Offline")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(val.dockerAvailable ? .primary : .secondary)
                    } else {
                        Text(DiskCleanupEngine.formatByteTally(val.reclaimableBytes))
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        Text("\(val.fileCount) files")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }

    private var confirmationBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Confirm Cache Cleanup")
                .font(.system(size: 14, weight: .semibold))

            VStack(alignment: .leading, spacing: 6) {
                summaryRow("Reclaimable Estimate", DiskCleanupEngine.formatByteTally(selectedBytes))
                summaryRow("Files to Remove", "\(selectedFiles)")
                summaryRow("Current Disk Free", SystemStats.formatSize(monitor.disk.availableBytes))
                summaryRow("Selected Categories", items.filter(\.isEnabled).map(\.title).joined(separator: ", "))
            }
            .padding(12)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))

            if !activeWarnings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("ACTIVE BUILD WARNINGS")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                    ForEach(activeWarnings, id: \.self) { w in
                        Text("• \(w)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }

            Spacer(minLength: 8)

            HStack {
                Button("Back") { phase = .preview }
                    .buttonStyle(.bordered)
                Spacer()
                Button("Clean \(DiskCleanupEngine.formatByteTally(selectedBytes)) Now") {
                    phase = .cleaning
                    Task { await runCleanup() }
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
    }

    private func completedBody(_ result: DiskCleanupEngine.ExecutionResult) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(.green)
                    .font(.system(size: 18))
                Text("Cleanup Complete")
                    .font(.system(size: 14, weight: .semibold))
            }

            HStack(spacing: 12) {
                deltaCard("Before Free", SystemStats.formatSize(result.beforeFreeBytes), .secondary)
                Image(systemName: "arrow.right")
                    .foregroundStyle(.secondary)
                deltaCard("Reclaimed (measured)", DiskCleanupEngine.formatByteTally(result.measuredReclaimedBytes), .green)
                Image(systemName: "arrow.right")
                    .foregroundStyle(.secondary)
                deltaCard("After Free", SystemStats.formatSize(result.afterFreeBytes), theme.accent)
            }

            Text("Removed \(result.deletedFiles) files, about \(DiskCleanupEngine.formatByteTally(result.estimatedUnlinkedBytes)) by file size (estimate). "
                 + "Reclaimed is the measured change in free space: hard links, APFS clones and local snapshots can keep blocks in use.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            if !result.errors.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("NOTES (\(result.errors.count))")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                    ForEach(result.errors.prefix(4), id: \.self) { err in
                        Text("• \(err)")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private func deltaCard(_ label: String, _ value: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 15, weight: .semibold, design: .monospaced))
                .foregroundStyle(color)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }

    private func summaryRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 140, alignment: .leading)
            Text(value)
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
            Spacer()
        }
    }

    private func runScan() async {
        let res = await DiskCleanupEngine.scan()
        await MainActor.run {
            self.scanResult = res
            self.items = res.items
            self.phase = .preview
        }
    }

    private func runCleanup() async {
        let before = monitor.disk.availableBytes
        let res = await DiskCleanupEngine.execute(items: items, beforeFreeBytes: before)
        await MainActor.run {
            monitor.refreshDiskNow()
            self.phase = .completed(res)
        }
    }
}
