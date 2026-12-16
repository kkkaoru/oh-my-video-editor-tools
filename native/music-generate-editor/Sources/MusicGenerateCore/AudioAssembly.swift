import AVFoundation
import Foundation

/// Joins, folds and places rendered audio: the seam-free loop, the stitched long song, and the
/// new part before or after the recording it was made from.
public enum AudioAssembly {
    public enum Failure: Error, CustomStringConvertible {
        case unreadable(String)

        public var description: String {
            switch self {
            case .unreadable(let path): "cannot read audio at \(path)"
            }
        }
    }

    /// Stereo 48 kHz float, the format ACE writes and the one every join works in.
    public static let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!

    public static func read(_ url: URL) throws -> AVAudioPCMBuffer {
        let file = try AVAudioFile(forReading: url)
        let source = file.processingFormat
        guard
            let raw = AVAudioPCMBuffer(
                pcmFormat: source, frameCapacity: AVAudioFrameCount(file.length)),
            file.length > 0
        else { throw Failure.unreadable(url.path) }
        try file.read(into: raw)
        if source.sampleRate == format.sampleRate, source.channelCount == format.channelCount {
            return raw
        }
        guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: raw.frameLength)
        else {
            throw Failure.unreadable(url.path)
        }
        let converter = AVAudioConverter(from: source, to: format)
        var consumed = false
        var error: NSError?
        converter?.convert(to: converted, error: &error) { _, status in
            if consumed {
                status.pointee = .endOfStream
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return raw
        }
        if error != nil { throw Failure.unreadable(url.path) }
        return converted
    }

    public static func write(_ buffer: AVAudioPCMBuffer, to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(
            forWriting: url, settings: settings,
            commonFormat: .pcmFormatFloat32, interleaved: false
        )
        try file.write(from: buffer)
    }

    /// Folds the tail into the head over `crossfade` seconds, so the file repeats without a seam.
    public static func fold(_ buffer: AVAudioPCMBuffer, crossfade: Double) throws
        -> AVAudioPCMBuffer
    {
        let frames = Int(buffer.frameLength)
        let fade = min(Int(crossfade * format.sampleRate), frames / 3)
        guard fade > 0,
            let out = AVAudioPCMBuffer(
                pcmFormat: format, frameCapacity: AVAudioFrameCount(frames - fade)
            ), let source = buffer.floatChannelData, let target = out.floatChannelData
        else { return buffer }
        let kept = frames - fade
        for channel in 0..<2 {
            AcceleratedDSP.copy(target: target[channel], source: source[channel], count: kept)
            AcceleratedDSP.crossfade(
                head: source[channel], tail: source[channel] + kept, out: target[channel],
                count: fade, fade: fade)
        }
        out.frameLength = AVAudioFrameCount(kept)
        return out
    }

    /// Runs the parts one after another, overlapping each join by `crossfade` seconds.
    public static func concat(_ parts: [AVAudioPCMBuffer], crossfade: Double) throws
        -> AVAudioPCMBuffer
    {
        guard let first = parts.first else { throw Failure.unreadable("no parts") }
        guard parts.count > 1 else { return first }
        let fade = max(0, Int(crossfade * format.sampleRate))
        let total = parts.reduce(0) { $0 + Int($1.frameLength) } - fade * (parts.count - 1)
        guard
            let out = AVAudioPCMBuffer(
                pcmFormat: format, frameCapacity: AVAudioFrameCount(max(1, total))),
            let target = out.floatChannelData
        else { throw Failure.unreadable("cannot allocate \(total) frames") }
        var cursor = 0
        for (index, part) in parts.enumerated() {
            guard let source = part.floatChannelData else { continue }
            let frames = Int(part.frameLength)
            let start = cursor - (index == 0 ? 0 : fade)
            let first = max(0, -start)
            let last = min(frames, total - start)
            for channel in 0..<2 {
                guard first < last else { continue }
                let destination = target[channel] + start
                let data = source[channel]
                let join = index == 0 ? first : min(last, max(first, fade))
                if join > first {
                    AcceleratedDSP.crossfade(
                        head: destination + first, tail: data + first,
                        out: destination + first, count: join - first, fade: fade,
                        offset: first)
                }
                if last > join {
                    AcceleratedDSP.copy(
                        target: destination + join, source: data + join, count: last - join)
                }
            }
            cursor += frames
        }
        out.frameLength = AVAudioFrameCount(max(1, total))
        return out
    }

    /// Repeats `part` until it covers `seconds`, cutting the last copy at the boundary.
    public static func repeatPart(_ part: AVAudioPCMBuffer, toCover seconds: Double) throws
        -> AVAudioPCMBuffer
    {
        let wanted = Int(seconds * format.sampleRate)
        let frames = Int(part.frameLength)
        guard frames > 0, wanted > frames else { return part }
        let copies = Int(ceil(Double(wanted) / Double(frames)))
        return try concat(Array(repeating: part, count: max(1, copies)), crossfade: 0)
    }

    /// Cuts or pads `buffer` to exactly `seconds`, so a song is always as long as it was asked
    /// for. A loop is repeated first: the asked-for length is filled with the loop rather than
    /// with silence, and the seam the fold made stays at the wrap.
    public static func fit(_ buffer: AVAudioPCMBuffer, toSeconds seconds: Double, loop: Bool)
        throws -> AVAudioPCMBuffer
    {
        let wanted = Int((seconds * format.sampleRate).rounded())
        guard wanted > 0 else { return buffer }
        var source = buffer
        if loop, Int(source.frameLength) < wanted {
            source = try repeatPart(source, toCover: seconds)
        }
        let frames = Int(source.frameLength)
        guard frames != wanted,
            let out = AVAudioPCMBuffer(
                pcmFormat: format, frameCapacity: AVAudioFrameCount(wanted)),
            let target = out.floatChannelData, let data = source.floatChannelData
        else { return source }
        let copied = min(frames, wanted)
        for channel in 0..<2 {
            AcceleratedDSP.copy(target: target[channel], source: data[channel], count: copied)
            AcceleratedDSP.zero(target[channel] + copied, count: wanted - copied)
        }
        out.frameLength = AVAudioFrameCount(wanted)
        return out
    }

    /// The new audio before or after the recording, or alone.
    public static func place(
        generated: AVAudioPCMBuffer,
        source: AVAudioPCMBuffer?,
        placement: Placement,
        crossfade: Double
    ) throws -> AVAudioPCMBuffer {
        guard let source, placement != .replace else { return generated }
        let parts = placement == .before ? [generated, source] : [source, generated]
        return try concat(parts, crossfade: crossfade)
    }

    /// Seconds of a buffer.
    public static func seconds(_ buffer: AVAudioPCMBuffer) -> Double {
        Double(buffer.frameLength) / format.sampleRate
    }
}
