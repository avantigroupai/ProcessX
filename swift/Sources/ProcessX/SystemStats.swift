import AppKit
import Darwin
import Foundation
import IOKit

enum DiskHealth: String, Equatable {
    case healthy  = "healthy"
    case tight    = "tight"
    case critical = "critical"

    var label: String {
        switch self {
        case .healthy:  return "Healthy"
        case .tight:    return "Tight"
        case .critical: return "Critical"
        }
    }
}

struct DiskStats: Equatable {
    static let criticalBytes: UInt64 = 10 * 1_073_741_824   // 10 GB
    static let tightBytes: UInt64    = 25 * 1_073_741_824   // 25 GB
    static let criticalFreeRatio: Double = 0.05
    static let tightFreeRatio: Double    = 0.10

    var volumePath: String = "/System/Volumes/Data"
    var volumeName: String = "Macintosh HD"
    var totalBytes: UInt64 = 0
    /// Immediate free space (`volumeAvailableCapacityKey`), excluding purgeable caches.
    var availableBytes: UInt64 = 0
    /// Total headroom macOS can reclaim for important usage (`volumeAvailableCapacityForImportantUsageKey`).
    var availableForImportantUsageBytes: UInt64 = 0

    var purgeableBytes: UInt64 {
        availableForImportantUsageBytes > availableBytes
            ? availableForImportantUsageBytes - availableBytes
            : 0
    }

    var usedBytes: UInt64 {
        totalBytes > availableBytes ? totalBytes - availableBytes : 0
    }

    var usedRatio: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1, max(0, Double(usedBytes) / Double(totalBytes)))
    }

    var freeRatio: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1, max(0, Double(availableBytes) / Double(totalBytes)))
    }

    var health: DiskHealth {
        Self.classifyHealth(availableBytes: availableBytes, totalBytes: totalBytes)
    }

    static func classifyHealth(availableBytes: UInt64, totalBytes: UInt64) -> DiskHealth {
        guard totalBytes > 0 else { return .healthy }
        let ratio = Double(availableBytes) / Double(totalBytes)
        if availableBytes < criticalBytes || ratio < criticalFreeRatio {
            return .critical
        }
        if availableBytes < tightBytes || ratio < tightFreeRatio {
            return .tight
        }
        return .healthy
    }

    static func from(volumePath: String,
                     volumeName: String,
                     total: Int64?,
                     available: Int64?,
                     importantUsage: Int64?) -> DiskStats {
        let safeTotal = UInt64(max(0, total ?? 0))
        let safeAvail = min(safeTotal, UInt64(max(0, available ?? 0)))
        let safeImportant = min(safeTotal, max(safeAvail, UInt64(max(0, importantUsage ?? 0))))
        return DiskStats(
            volumePath: volumePath,
            volumeName: volumeName.isEmpty ? "Macintosh HD" : volumeName,
            totalBytes: safeTotal,
            availableBytes: safeAvail,
            availableForImportantUsageBytes: safeImportant
        )
    }
}

enum SwapActivityState: String, Equatable {
    case none       = "none"
    case coldIdle   = "cold"
    case active     = "active"
    case thrashing  = "thrashing"

    var label: String {
        switch self {
        case .none:      return "No swap"
        case .coldIdle:  return "Cold idle"
        case .active:    return "Active paging"
        case .thrashing: return "Thrashing"
        }
    }
}

struct MemoryStats: Equatable {
    var used: UInt64 = 0
    var total: UInt64 = 0
    var compressedBytes: UInt64 = 0
    var pressure: String = "normal"   // normal | warning | critical
    var swapUsed: UInt64 = 0
    var swapTotal: UInt64 = 0
    var swapFree: UInt64 = 0
    var swapEncrypted: Bool = false
    var cumulativePageins: UInt64 = 0
    var cumulativePageouts: UInt64 = 0
    var cumulativeSwapins: UInt64 = 0
    var cumulativeSwapouts: UInt64 = 0
    var pageoutsPerSec: Double = 0
    var swapoutsPerSec: Double = 0

    var isThrashing: Bool {
        swapoutsPerSec >= 1.0 || pageoutsPerSec >= 64.0
    }

    var swapActivity: SwapActivityState {
        if isThrashing { return .thrashing }
        if swapoutsPerSec > 0.05 || pageoutsPerSec >= 5.0 { return .active }
        if swapUsed > 0 { return .coldIdle }
        return .none
    }
}

struct SwapDiskDiagnosis: Equatable {
    var diskHealth: DiskHealth
    var swapActivity: SwapActivityState
    /// Ratio of immediate free disk space to swap used (nil when swapUsed == 0).
    var headroomRatio: Double?
    /// True when free disk is < 2x swapUsed (when swapUsed > 0) or < 20 GB.
    var isHeadroomTight: Bool
    var headline: String
    var detail: String
    var hint: String
}

/// Memory, Disk, GPU and frontmost-app readings — all via system APIs.
enum SystemStats {
    /// `mach_host_self()` hands out a new send-right reference on every call;
    /// asked every tick it is a slow port-reference leak. Fetch it once.
    private static let hostPort = mach_host_self()


    static let coreCount = ProcessInfo.processInfo.activeProcessorCount

    /// host_statistics64 + vm.swapusage instead of parsing `vm_stat` / `sysctl` text.
    static func memory(previous: MemoryStats? = nil, elapsedSeconds: TimeInterval = 0) -> MemoryStats {
        var s = MemoryStats()
        s.total = ProcessInfo.processInfo.physicalMemory

        var vmStat = vm_statistics64()
        var count = UInt32(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &vmStat) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(hostPort, HOST_VM_INFO64, $0, &count)
            }
        }
        if kr == KERN_SUCCESS {
            let page = UInt64(vm_kernel_page_size)
            let compressed = UInt64(vmStat.compressor_page_count) * page
            s.compressedBytes = compressed
            // "Used" the way Activity Monitor means it: what can't be reclaimed cheaply.
            s.used = (UInt64(vmStat.active_count) + UInt64(vmStat.wire_count)) * page + compressed
            s.cumulativePageins = UInt64(vmStat.pageins)
            s.cumulativePageouts = UInt64(vmStat.pageouts)
            s.cumulativeSwapins = UInt64(vmStat.swapins)
            s.cumulativeSwapouts = UInt64(vmStat.swapouts)
        }

        s.pressure = pressureLevel(usedRatio: s.total > 0 ? Double(s.used) / Double(s.total) : 0)
        let swap = swapUsageDetails()
        s.swapUsed = swap.used
        s.swapTotal = swap.total
        s.swapFree = swap.avail
        s.swapEncrypted = swap.encrypted

        if let prev = previous {
            let rates = computeSwapRates(
                prevPageouts: prev.cumulativePageouts,
                prevSwapouts: prev.cumulativeSwapouts,
                currPageouts: s.cumulativePageouts,
                currSwapouts: s.cumulativeSwapouts,
                elapsedSeconds: elapsedSeconds
            )
            s.pageoutsPerSec = rates.pageoutsPerSec
            s.swapoutsPerSec = rates.swapoutsPerSec
        }
        return s
    }

    static func computeSwapRates(prevPageouts: UInt64,
                                 prevSwapouts: UInt64,
                                 currPageouts: UInt64,
                                 currSwapouts: UInt64,
                                 elapsedSeconds: TimeInterval) -> (pageoutsPerSec: Double, swapoutsPerSec: Double) {
        guard elapsedSeconds > 0 else { return (0, 0) }
        let pageDelta = currPageouts >= prevPageouts ? currPageouts - prevPageouts : 0
        let swapDelta = currSwapouts >= prevSwapouts ? currSwapouts - prevSwapouts : 0
        return (Double(pageDelta) / elapsedSeconds, Double(swapDelta) / elapsedSeconds)
    }

    static func formatSwapSummary(_ mem: MemoryStats) -> String {
        guard mem.swapTotal > 0 || mem.swapUsed > 0 else { return "0 MB" }
        let enc = mem.swapEncrypted ? " · Encrypted" : ""
        return "\(formatSize(mem.swapUsed)) / \(formatSize(mem.swapTotal))\(enc)"
    }

    /// Reads volume capacity via O(1) URL resource values with `statfs` fallback.
    /// Never runs `du` or recursive directory scans.
    static func disk(at preferredPath: String = "/System/Volumes/Data") -> DiskStats {
        let candidates = preferredPath == "/" ? ["/"] : [preferredPath, "/"]
        for path in candidates {
            let url = URL(fileURLWithPath: path)
            let keys: Set<URLResourceKey> = [
                .volumeTotalCapacityKey,
                .volumeAvailableCapacityKey,
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeNameKey
            ]
            if let values = try? url.resourceValues(forKeys: keys),
               let total = values.volumeTotalCapacity, total > 0 {
                let avail = values.volumeAvailableCapacity.map { Int64($0) }
                let important = values.volumeAvailableCapacityForImportantUsage
                return DiskStats.from(
                    volumePath: path,
                    volumeName: values.volumeName ?? "Macintosh HD",
                    total: Int64(total),
                    available: avail,
                    importantUsage: important
                )
            }
            var fs = statfs()
            if statfs(path, &fs) == 0, fs.f_blocks > 0 {
                let bsize = UInt64(fs.f_bsize)
                let total = UInt64(fs.f_blocks) * bsize
                let avail = UInt64(fs.f_bavail) * bsize
                return DiskStats(
                    volumePath: path,
                    volumeName: "Macintosh HD",
                    totalBytes: total,
                    availableBytes: avail,
                    availableForImportantUsageBytes: avail
                )
            }
        }
        return DiskStats(volumePath: preferredPath)
    }

    static func diagnose(memory mem: MemoryStats, disk: DiskStats) -> SwapDiskDiagnosis {
        let health = disk.health
        let activity = mem.swapActivity
        let ratio: Double? = mem.swapUsed > 0
            ? Double(disk.availableBytes) / Double(mem.swapUsed)
            : nil
        let twentyGB: UInt64 = 20 * 1_073_741_824
        let tightHeadroom = disk.totalBytes > 0 && (
            disk.availableBytes < twentyGB || (ratio.map { $0 < 2.0 } ?? false)
        )
        let ratioText = ratio.map { String(format: " (%.1f× swap)", $0) } ?? ""
        let freePct = Int((disk.freeRatio * 100).rounded())

        if health == .critical && (activity == .thrashing || activity == .active || mem.pressure != "normal") {
            return SwapDiskDiagnosis(
                diskHealth: health,
                swapActivity: activity,
                headroomRatio: ratio,
                isHeadroomTight: true,
                headline: "Critical disk headroom — swap & UI stalls likely",
                detail: "Only \(formatSize(disk.availableBytes)) free (\(freePct)%) with \(formatSize(mem.swapUsed)) swap used\(ratioText). APFS allocator fragmentation and depleted SSD SLC write cache slow swapfile growth, causing stalls during Xcode, Playwright, or large builds.",
                hint: "Free disk space immediately (target > 25 GB) or quit top memory-heavy apps."
            )
        }

        if health == .critical {
            let purgeHint = disk.purgeableBytes >= 536_870_912
                ? "Clear caches or large files; \(formatSize(disk.purgeableBytes)) is marked purgeable by macOS."
                : "Free at least 15–25 GB to restore healthy APFS & swap headroom."
            return SwapDiskDiagnosis(
                diskHealth: health,
                swapActivity: activity,
                headroomRatio: ratio,
                isHeadroomTight: true,
                headline: "Critical free disk space (\(formatSize(disk.availableBytes)))",
                detail: "APFS copy-on-write and SSD SLC write cache degrade sharply below 10 GB or 5% free. Any memory spike that spills to swap will stall.",
                hint: purgeHint
            )
        }

        if health == .tight || tightHeadroom {
            return SwapDiskDiagnosis(
                diskHealth: health,
                swapActivity: activity,
                headroomRatio: ratio,
                isHeadroomTight: true,
                headline: "Tight swap headroom — SSD cache & APFS constrained",
                detail: "\(formatSize(disk.availableBytes)) free vs \(formatSize(mem.swapUsed)) swap used\(ratioText). Low headroom reduces SSD SLC write cache and fragments APFS extents when macOS expands swapfiles.",
                hint: "Keep > 25 GB and > 2× swap free for smooth compiles and browser workloads."
            )
        }

        if activity == .thrashing {
            return SwapDiskDiagnosis(
                diskHealth: health,
                swapActivity: activity,
                headroomRatio: ratio,
                isHeadroomTight: false,
                headline: "Active memory thrashing (\(String(format: "%.0f", mem.swapoutsPerSec))/s swapouts)",
                detail: "Disk headroom is healthy (\(formatSize(disk.availableBytes)) free), but macOS is actively paging to SSD. Latency comes from RAM pressure rather than disk space.",
                hint: "Sort by Memory below to quit or cap the top RAM consumers."
            )
        }

        if activity == .coldIdle || activity == .active {
            return SwapDiskDiagnosis(
                diskHealth: health,
                swapActivity: activity,
                headroomRatio: ratio,
                isHeadroomTight: false,
                headline: activity == .active ? "Healthy headroom · active paging" : "Healthy headroom · cold idle swap",
                detail: "\(formatSize(mem.swapUsed)) swap is allocated (\(String(format: "%.1f", mem.swapoutsPerSec))/s swapouts). \(formatSize(disk.availableBytes)) free gives ample APFS & SSD SLC cache margin.",
                hint: activity == .coldIdle
                    ? "Cold idle swap does not slow foreground apps."
                    : "Watch memory pressure if paging continues to climb."
            )
        }

        return SwapDiskDiagnosis(
            diskHealth: health,
            swapActivity: activity,
            headroomRatio: ratio,
            isHeadroomTight: false,
            headline: "Healthy disk & memory headroom",
            detail: "\(formatSize(disk.availableBytes)) free (\(freePct)% of \(formatSize(disk.totalBytes))). Plenty of headroom for APFS, SSD SLC write cache, and future swap.",
            hint: "System is running in RAM with zero swap pressure."
        )
    }

    static func formatSize(_ b: UInt64) -> String {
        let tb = Double(b) / 1_099_511_627_776
        if tb >= 1 { return String(format: "%.2f TB", tb) }
        let gb = Double(b) / 1_073_741_824
        if gb >= 1 { return String(format: gb >= 10 ? "%.1f GB" : "%.2f GB", gb) }
        return "\(b / 1_048_576) MB"
    }

    private static func pressureLevel(usedRatio: Double) -> String {
        // The kernel's own view first; fall back to a ratio if unavailable.
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 {
            switch level {
            case 4: return "critical"
            case 2: return "warning"
            case 1: return "normal"
            default: break
            }
        }
        if usedRatio > 0.94 { return "critical" }
        if usedRatio > 0.86 { return "warning" }
        return "normal"
    }

    private static func swapUsageDetails() -> (used: UInt64, total: UInt64, avail: UInt64, encrypted: Bool) {
        var xsu = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &xsu, &size, nil, 0) == 0 else {
            return (0, 0, 0, false)
        }
        return (xsu.xsu_used, xsu.xsu_total, xsu.xsu_avail, xsu.xsu_encrypted != 0)
    }

    /// GPU utilization straight from the IORegistry — no `ioreg` subprocess, no
    /// regex over its text. Device-wide, not per-process — see
    /// `gpuTimeByPID()` below for the per-process reading, which lives under a
    /// different registry class entirely.
    ///
    /// Reads the one property it needs. `IORegistryEntryCreateCFProperties`
    /// copies and unserialises the accelerator's *entire* property table —
    /// measured 2.68 ms per call against 0.063 ms for this single key.
    static func gpuUtilization() -> Int? {
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IOAccelerator"),
                                           &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        var best: Int?
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            guard let prop = IORegistryEntryCreateCFProperty(entry, "PerformanceStatistics" as CFString,
                                                             kCFAllocatorDefault, 0)?.takeRetainedValue(),
                  let stats = prop as? [String: Any],
                  let util = stats["Device Utilization %"] as? Int else { continue }
            best = max(best ?? 0, util)
        }
        return best
    }

    /// Cumulative GPU nanoseconds per pid — no admin rights needed, unlike
    /// `powermetrics --show-process-gpu` (root-only, and unreliable across
    /// hardware besides). Every process holding a Metal/GPU connection shows
    /// up as an `AGXDeviceUserClient` under the accelerator, and each one
    /// carries its owning process (`IOUserClientCreator`, e.g. "pid 429,
    /// WindowServer") and a running total of GPU time per command queue
    /// (`AppUsage`'s `accumulatedGPUTime`, in nanoseconds — confirmed live by
    /// sampling twice and watching it increase). This is a monotonic counter,
    /// like `cputime` — callers diff two readings over the elapsed wall-clock
    /// gap to get a rate, the same shape `ProcSample.cpuPct` already arrives
    /// in. A pid can own more than one client (Metal apps commonly do), so
    /// this sums every client's usage onto that pid.
    ///
    /// The user clients are not "matched" services, so
    /// `IOServiceGetMatchingServices("AGXDeviceUserClient")` finds nothing
    /// (confirmed by hand). Until 1.2.12 this therefore walked the *whole*
    /// IOService plane recursively — ~2,000 registry entries, measured 11.9 ms
    /// and 8,115 Mach traps per call, every tick, the single largest cost in
    /// the sampling path. The clients hang off the accelerator, so this walks
    /// only each `IOAccelerator`'s own subtree (recursively, in case a driver
    /// nests them) and fetches the two properties it reads instead of the
    /// whole table: measured 1.8 ms and ~390 Mach traps for the same 93
    /// clients.
    static func gpuTimeByPID() -> [pid_t: UInt64] {
        var accelerators = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"),
                                           &accelerators) == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(accelerators) }

        var out: [pid_t: UInt64] = [:]
        while case let acc = IOIteratorNext(accelerators), acc != 0 {
            defer { IOObjectRelease(acc) }
            var iterator = io_iterator_t()
            guard IORegistryEntryCreateIterator(acc, kIOServicePlane,
                                                IOOptionBits(kIORegistryIterateRecursively),
                                                &iterator) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(iterator) }
            while case let entry = IOIteratorNext(iterator), entry != 0 {
                defer { IOObjectRelease(entry) }
                guard IOObjectConformsTo(entry, "AGXDeviceUserClient") != 0,
                      let creator = IORegistryEntryCreateCFProperty(entry, "IOUserClientCreator" as CFString,
                                                                    kCFAllocatorDefault, 0)?
                          .takeRetainedValue() as? String,
                      let pid = parseCreatorPID(creator),
                      let usage = IORegistryEntryCreateCFProperty(entry, "AppUsage" as CFString,
                                                                  kCFAllocatorDefault, 0)?
                          .takeRetainedValue() as? [[String: Any]] else { continue }
                let total = usage.reduce(UInt64(0)) { sum, queue in
                    sum + ((queue["accumulatedGPUTime"] as? NSNumber)?.uint64Value ?? 0)
                }
                out[pid, default: 0] += total
            }
        }
        return out
    }

    /// "pid 429, WindowServer" -> 429. Scanned by hand, matching
    /// `Grouping.appName(of:)`'s "no regex in the sampling path" rule.
    private static func parseCreatorPID(_ creator: String) -> pid_t? {
        guard creator.hasPrefix("pid ") else { return nil }
        let rest = creator.dropFirst(4)
        let digits = rest.prefix { $0.isNumber }
        return digits.isEmpty ? nil : pid_t(digits)
    }


    /// Machine-wide CPU time from `HOST_CPU_LOAD_INFO`: one Mach call, no
    /// process walk — this is all the menu-bar percentage needs. Raw
    /// cumulative ticks (user, system, idle, nice) summed over every core.
    /// They are 32-bit and summed across cores, so they wrap after weeks of
    /// uptime: only ever diff them with `busyShare`, which subtracts modulo
    /// 2^32.
    struct HostCPUTicks: Equatable { var user, system, idle, nice: UInt32 }

    static func hostCPUTicks() -> HostCPUTicks? {
        var load = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &load) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(hostPort, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return HostCPUTicks(user: load.cpu_ticks.0, system: load.cpu_ticks.1,
                            idle: load.cpu_ticks.2, nice: load.cpu_ticks.3)
    }

    /// Share of the whole machine busy between two readings, 0...100, or nil
    /// when no ticks elapsed.
    static func busyShare(from a: HostCPUTicks, to b: HostCPUTicks) -> Double? {
        let busy = Double(b.user &- a.user) + Double(b.system &- a.system) + Double(b.nice &- a.nice)
        let total = busy + Double(b.idle &- a.idle)
        guard total > 0 else { return nil }
        return min(100, max(0, busy / total * 100))
    }

    /// NSWorkspace instead of two `lsappinfo` subprocesses.
    static func frontmostPID() -> pid_t? {
        NSWorkspace.shared.frontmostApplication?.processIdentifier
    }
}
