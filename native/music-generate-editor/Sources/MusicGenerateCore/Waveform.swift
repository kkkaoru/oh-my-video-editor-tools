import AVFoundation
import Foundation

/// The shape of a clip's audio, reduced to a fixed number of peaks so the timeline can draw it.
///
/// One bucket is the loudest absolute sample in its slice, which is what a DAW shows: the envelope
/// reads the same whether the clip is a drum loop or a pad.
public enum Waveform {
    /// `count` peaks in 0…1, taken across the whole buffer.
    public static func peaks(_ buffer: AVAudioPCMBuffer, count: Int = 240) -> [Double] {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0, count > 0 else {
            return []
        }
        let frames = Int(buffer.frameLength)
        let buckets = min(count, frames)
        var peaks = [Double](repeating: 0, count: buckets)
        let width = max(1, frames / buckets)
        for bucket in 0..<buckets {
            let start = bucket * width
            let end = min(frames, start + width)
            var loudest: Float = 0
            for index in start..<end {
                for channel in 0..<Int(buffer.format.channelCount) {
                    loudest = max(loudest, abs(data[channel][index]))
                }
            }
            peaks[bucket] = min(1, Double(loudest))
        }
        return peaks
    }

    /// Peaks read from a file, or an empty list when it cannot be read.
    public static func peaks(of url: URL, count: Int = 240) -> [Double] {
        guard let buffer = try? AudioAssembly.read(url) else { return [] }
        return peaks(buffer, count: count)
    }
}
