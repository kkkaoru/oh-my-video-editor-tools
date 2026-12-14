import Foundation

/// What the machine has for the engines: the memory left and how much the running engine holds.
///
/// Apple silicon shares one pool between the CPU and the GPU, so there is no separate video
/// memory to report; the app says so rather than printing a number that means nothing.
public struct SystemStatus: Sendable {
    public var totalBytes: UInt64
    public var availableBytes: UInt64
    public var unifiedMemory: Bool

    public var usedBytes: UInt64 { totalBytes > availableBytes ? totalBytes - availableBytes : 0 }

    public var totalText: String { Self.gigabytes(totalBytes) }
    public var availableText: String { Self.gigabytes(availableBytes) }
    public var usedText: String { Self.gigabytes(usedBytes) }

    public static func gigabytes(_ bytes: UInt64) -> String {
        String(format: "%.1f GB", Double(bytes) / 1_073_741_824)
    }

    public static func read() -> SystemStatus {
        var total: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        if sysctlbyname("hw.memsize", &total, &size, nil, 0) != 0 { total = 0 }

        var statistics = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let read =
            withUnsafeMutablePointer(to: &statistics) { pointer -> Int32 in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                    host_statistics64(mach_host_self(), HOST_VM_INFO64, rebound, &count)
                }
            }
        let pageSize = UInt64(getpagesize())
        // Free and inactive pages are what a new model can take; wired and active are in use.
        let free = read == KERN_SUCCESS ? UInt64(statistics.free_count) * pageSize : 0
        let inactive = read == KERN_SUCCESS ? UInt64(statistics.inactive_count) * pageSize : 0
        #if arch(arm64)
            let unified = true
        #else
            let unified = false
        #endif
        return SystemStatus(
            totalBytes: total, availableBytes: free + inactive, unifiedMemory: unified)
    }
}
