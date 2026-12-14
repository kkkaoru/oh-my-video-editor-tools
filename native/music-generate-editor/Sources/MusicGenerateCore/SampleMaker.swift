import AVFoundation
import Foundation

/// Makes sounds rather than parts: a single hit, a loop cut to whole bars, or a texture, then
/// shapes the raw model output into something a track can use.
public enum SampleMaker {
    public enum Kind: String, CaseIterable, Identifiable, Codable, Sendable {
        case oneShot
        case loop
        case texture

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .oneShot: Loc.t("One-shot")
            case .loop: Loc.t("Loop")
            case .texture: Loc.t("Texture")
            }
        }

        public var detail: String {
            switch self {
            case .oneShot: "A kick, a hit, a whoosh: the clip starts on the attack"
            case .loop: "Cut to whole bars at the song's tempo, tail folded into the head"
            case .texture: "Rain, a crowd, a drone: kept as it comes"
            }
        }

        /// The caption fragment that steers the engine towards this kind of sound.
        public var captionPrefix: String {
            switch self {
            case .oneShot: "single one-shot sample, dry, close"
            case .loop: "short seamless loop"
            case .texture: "sustained texture, even, no rhythm"
            }
        }
    }

    /// The 30 ms the tail is folded over, long enough to hide the seam and short enough to keep
    /// the attack of a loop.
    public static let loopCrossfade = 0.03

    /// The level below which a one-shot is still silence, as a fraction of its own peak.
    private static let silenceRatio: Float = 0.02

    /// Seconds a `Kind` asks the engine for, so a loop gets a bar or two to be cut down from.
    public static func seconds(kind: Kind, bpm: Double, bars: Int) -> Double {
        switch kind {
        case .oneShot: 2
        case .loop: max(1, Double(bars)) * 4 * 60 / max(20, bpm)
        case .texture: 8
        }
    }

    /// Shapes raw engine output into the requested kind.
    public static func prepare(
        _ buffer: AVAudioPCMBuffer, kind: Kind, bpm: Double, bars: Int
    ) -> AVAudioPCMBuffer {
        switch kind {
        case .oneShot:
            return trimLeadingSilence(buffer) ?? buffer
        case .loop:
            let barFrames = Int(4 * 60 / max(20, bpm) * AudioAssembly.format.sampleRate)
            let cut = cutToWholeBars(buffer, barFrames: barFrames, bars: bars)
            // The model does not promise a seamless join, so fold the tail into the head.
            return (try? AudioAssembly.fold(cut, crossfade: loopCrossfade)) ?? cut
        case .texture:
            return buffer
        }
    }

    /// The buffer from its first audible frame, or nil when nothing in it is audible.
    public static func trimLeadingSilence(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let source = buffer.floatChannelData, buffer.frameLength > 0 else { return nil }
        let frames = Int(buffer.frameLength)
        var peak: Float = 0
        for channel in 0..<Int(buffer.format.channelCount) {
            for index in 0..<frames { peak = max(peak, abs(source[channel][index])) }
        }
        guard peak > 0 else { return nil }
        let threshold = peak * silenceRatio
        var first = frames
        for channel in 0..<Int(buffer.format.channelCount) {
            for index in 0..<frames where abs(source[channel][index]) > threshold {
                first = min(first, index)
                break
            }
        }
        guard first > 0, first < frames else { return buffer }
        // A short pre-roll keeps the attack from being clipped by the trim itself.
        let preroll = Int(0.005 * AudioAssembly.format.sampleRate)
        let start = max(0, first - preroll)
        return slice(buffer, from: start, frames: frames - start)
    }

    /// The first whole bars of the buffer, or the buffer when it is shorter than one bar.
    public static func cutToWholeBars(_ buffer: AVAudioPCMBuffer, barFrames: Int, bars: Int)
        -> AVAudioPCMBuffer
    {
        guard barFrames > 0, bars > 0 else { return buffer }
        let wanted = min(Int(buffer.frameLength), barFrames * bars)
        // Round down to a bar boundary so the loop repeats on the grid.
        let whole = (wanted / barFrames) * barFrames
        guard whole > 0, whole < Int(buffer.frameLength) else { return buffer }
        return slice(buffer, from: 0, frames: whole)
    }

    /// The first `seconds` of a buffer, cut on the exact frame. Used when a take is kept up to a
    /// point and the rest is written again.
    public static func slice(_ buffer: AVAudioPCMBuffer, from start: Double, seconds: Double)
        -> AVAudioPCMBuffer?
    {
        let rate = buffer.format.sampleRate
        let first = max(0, Int(start * rate))
        let wanted = min(Int(buffer.frameLength) - first, Int(seconds * rate))
        guard wanted > 0, first + wanted <= Int(buffer.frameLength) else { return nil }
        return slice(buffer, from: first, frames: wanted)
    }

    private static func slice(_ buffer: AVAudioPCMBuffer, from start: Int, frames: Int)
        -> AVAudioPCMBuffer
    {
        guard frames > 0,
            let out = AVAudioPCMBuffer(
                pcmFormat: buffer.format, frameCapacity: AVAudioFrameCount(frames)),
            let source = buffer.floatChannelData, let target = out.floatChannelData
        else { return buffer }
        for channel in 0..<Int(buffer.format.channelCount) {
            for index in 0..<frames { target[channel][index] = source[channel][start + index] }
        }
        out.frameLength = AVAudioFrameCount(frames)
        return out
    }
}
