import Darwin
import Foundation

/// Memory and swap in use, read by the app itself: both come from the kernel
/// without privileges, so they show even before the service is installed.
public struct MemoryStatus: Equatable, Sendable {
    /// Physical memory in use, in bytes, as Activity Monitor's "Memory Used".
    public var usedBytes: Double
    public var totalBytes: Double
    /// Swap in use, in bytes.
    public var swapUsedBytes: Double

    public init(usedBytes: Double, totalBytes: Double, swapUsedBytes: Double) {
        self.usedBytes = usedBytes
        self.totalBytes = totalBytes
        self.swapUsedBytes = swapUsedBytes
    }

    public var usedPercent: Double? {
        totalBytes > 0 ? usedBytes / totalBytes * 100 : nil
    }

    public static let gigabyte = 1_073_741_824.0

    /// A plausible reading for previews and snapshots: 11.5 of 16 GB, a little swap.
    public static let sample = MemoryStatus(usedBytes: 11.5 * gigabyte, totalBytes: 16 * gigabyte, swapUsedBytes: 0.3 * gigabyte)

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
        // Activity Monitor's "Memory Used": app memory (anonymous pages the
        // system cannot simply drop), wired, and what the compressor holds.
        // Free and file-backed cache pages are reclaimable, so they don't count.
        let app = Double(stats.internal_page_count) - Double(stats.purgeable_count)
        let used = (max(0, app) + Double(stats.wire_count) + Double(stats.compressor_page_count)) * page

        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        let swapUsed = sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 ? Double(swap.xsu_used) : 0

        return MemoryStatus(usedBytes: used, totalBytes: Double(ProcessInfo.processInfo.physicalMemory), swapUsedBytes: swapUsed)
    }
}
