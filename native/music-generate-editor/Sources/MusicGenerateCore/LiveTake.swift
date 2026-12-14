import Foundation

/// The audio a running generation has written so far.
///
/// ACE Music appends each rendered window to `audio.f32` as interleaved stereo float32, so the
/// song can be heard before it is finished. Only the frames past what was handed out last time
/// are returned, so nothing is played twice.
public struct LiveTake: Sendable {
    /// One interleaved stereo float32 frame.
    public static let bytesPerFrame = 8

    /// How many bytes have been handed out.
    public private(set) var offset: UInt64 = 0

    public init() {}

    /// The whole frames added since the last call, as interleaved float32.
    public mutating func next(in url: URL) -> Data {
        guard let size = fileSize(url) else { return Data() }
        let step = UInt64(Self.bytesPerFrame)
        guard size >= offset + step else { return Data() }
        let count = Int((size - offset) / step * step)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset)) != nil,
            let data = try? handle.read(upToCount: count)
        else { return Data() }
        offset += UInt64(data.count)
        return data
    }

    private func fileSize(_ url: URL) -> UInt64? {
        guard
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size]
                as? NSNumber
        else { return nil }
        return size.uint64Value
    }

    /// The recording of the run under `work` that is being written right now: the newest session
    /// folder holding an `audio.f32`.
    public static func newestRecording(under work: URL) -> URL? {
        let fileManager = FileManager.default
        let folders =
            (try? fileManager.contentsOfDirectory(
                at: work, includingPropertiesForKeys: [.contentModificationDateKey],
                options: .skipsHiddenFiles)) ?? []
        let found = folders.compactMap { folder -> (URL, Date)? in
            let file = folder.appending(path: "audio.f32")
            guard fileManager.fileExists(atPath: file.path),
                let date = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate
            else { return nil }
            return (file, date)
        }
        return found.max { $0.1 < $1.1 }?.0
    }
}
