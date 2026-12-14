import Foundation

/// What the machine has left while a song is being made: the memory in use and the room on the volume
/// the models live on. A render that runs out of either fails late, so the settings screen shows both
/// before a song is started rather than after it breaks.
public struct SystemMeters: Sendable, Equatable {
    /// 0…1 of the physical memory in use.
    public let memoryUsed: Double
    public let memoryTotal: Int64
    /// Bytes free on the volume holding the models, or nil when it cannot be read.
    public let diskFree: Int64?

    public init(memoryUsed: Double, memoryTotal: Int64, diskFree: Int64?) {
        self.memoryUsed = memoryUsed
        self.memoryTotal = memoryTotal
        self.diskFree = diskFree
    }

    /// Reads the machine as it is now. The model root is only asked for its free space, so an
    /// unreadable volume reports no figure instead of failing the screen.
    public static func read(modelRoot: URL) -> SystemMeters {
        let total = Int64(ProcessInfo.processInfo.physicalMemory)
        let used = total > 0 ? Double(Self.memoryInUse()) / Double(total) : 0
        let free =
            (try? modelRoot.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        return SystemMeters(
            memoryUsed: min(1, max(0, used)), memoryTotal: total, diskFree: free)
    }

    /// The memory the system counts as taken: active, wired and compressed pages.
    static func memoryInUse() -> Int64 {
        var statistics = vm_statistics64()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &statistics) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        let page = Int64(getpagesize())
        let pages =
            Int64(statistics.active_count) + Int64(statistics.wire_count)
            + Int64(statistics.compressor_page_count)
        return pages * page
    }

    /// "Memory 62% · 128 GB free on the models' volume": one line, and a missing disk figure is left
    /// out rather than shown as zero.
    public var summary: String {
        let memory = String(format: "Memory %.0f%%", memoryUsed * 100)
        guard let diskFree else { return memory }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return memory + " · " + formatter.string(fromByteCount: diskFree) + " free for models"
    }

    /// True when either figure is close enough to the edge that a long render would run out.
    public var isTight: Bool {
        if memoryUsed >= 0.92 { return true }
        // A gigabyte is roughly what one 60-second 16-bit take costs.
        if let diskFree, diskFree < 1_073_741_824 { return true }
        return false
    }
}
