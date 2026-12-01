import Darwin
import Foundation

/// How hard macOS works to find free memory, as Activity Monitor's "Memory
/// Pressure" graph. A full RAM is normal on macOS (it caches files in free
/// memory); pressure is what says the Mac is actually short of it.
public enum MemoryPressure: String, Codable, Sendable, CaseIterable {
    case normal
    case warning
    case critical

    /// `kern.memorystatus_vm_pressure_level`: 1 normal, 2 warning, 4 critical.
    init(level: Int32) {
        switch level {
        case 4...: self = .critical
        case 2...: self = .warning
        default: self = .normal
        }
    }
}

/// Memory and swap in use. Both come from the kernel without privileges, so
/// the app and `pulse status` read them directly, with or without the daemon.
public struct MemoryStatus: Codable, Equatable, Sendable {
    public static let gigabyte = 1_073_741_824.0

    /// Physical memory in use: app + wired + compressed, from the page counts (as `vm_stat`, `top`).
    /// Activity Monitor also counts purgeable caches and boot carve-outs; see the README.
    public var usedBytes: Double
    public var totalBytes: Double
    /// Anonymous memory of apps the system cannot simply drop.
    public var appBytes: Double
    /// Memory the kernel keeps resident.
    public var wiredBytes: Double
    /// What the compressor holds.
    public var compressedBytes: Double
    public var swapUsedBytes: Double
    /// Size of the swap files right now; macOS grows them as needed.
    public var swapTotalBytes: Double
    public var pressure: MemoryPressure

    public init(totalBytes: Double, appBytes: Double, wiredBytes: Double, compressedBytes: Double,
                swapUsedBytes: Double, swapTotalBytes: Double, pressure: MemoryPressure = .normal) {
        self.usedBytes = appBytes + wiredBytes + compressedBytes
        self.totalBytes = totalBytes
        self.appBytes = appBytes
        self.wiredBytes = wiredBytes
        self.compressedBytes = compressedBytes
        self.swapUsedBytes = swapUsedBytes
        self.swapTotalBytes = swapTotalBytes
        self.pressure = pressure
    }

    public var usedPercent: Double? {
        totalBytes > 0 ? usedBytes / totalBytes * 100 : nil
    }

    public var freeBytes: Double { max(0, totalBytes - usedBytes) }

    /// A plausible reading for previews, snapshots and tests: 11.5 of 16 GB, a little swap.
    public static let sample = MemoryStatus(totalBytes: 16 * gigabyte, appBytes: 4.5 * gigabyte, wiredBytes: 2 * gigabyte,
                                            compressedBytes: 5 * gigabyte, swapUsedBytes: 0.3 * gigabyte, swapTotalBytes: 1 * gigabyte)

    /// Each `mach_host_self()` call adds a reference to the port; at one read per
    /// tick that would grow for as long as the app runs, so it is taken once.
    private static let host = mach_host_self()

    /// The current reading, or nil if the kernel refuses it.
    public static func current() -> MemoryStatus? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        // The page size the counts above are expressed in (16 KB on Apple silicon).
        var pageSize: vm_size_t = 0
        guard host_page_size(host, &pageSize) == KERN_SUCCESS else { return nil }
        let page = Double(pageSize)
        // Free and file-backed cache pages are reclaimable, so they don't count as used.
        let app = max(0, Double(stats.internal_page_count) - Double(stats.purgeable_count)) * page

        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        let hasSwap = sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0

        var level: Int32 = 1
        var levelSize = MemoryLayout<Int32>.size
        _ = sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &levelSize, nil, 0)

        return MemoryStatus(
            totalBytes: Double(ProcessInfo.processInfo.physicalMemory),
            appBytes: app,
            wiredBytes: Double(stats.wire_count) * page,
            compressedBytes: Double(stats.compressor_page_count) * page,
            swapUsedBytes: hasSwap ? Double(swap.xsu_used) : 0,
            swapTotalBytes: hasSwap ? Double(swap.xsu_total) : 0,
            pressure: MemoryPressure(level: level)
        )
    }
}
