import AVFoundation
import Foundation

/// Renders an arrangement to one stereo buffer: clips trimmed and shaped, lane level and pan,
/// the channel strip applied, then everything summed. The DAW export and the preview both use
/// this, so what is heard is what is written.
public enum Mixdown {
    public enum Failure: Error, CustomStringConvertible {
        case empty
        case unreadable(String)

        public var description: String {
            switch self {
            case .empty: "the arrangement has no clips"
            case .unreadable(let path): "cannot read \(path)"
            }
        }
    }

    /// Mixes every audible lane. `resolve` turns a clip's `file` into a URL.
    public static func render(
        _ arrangement: Arrangement,
        resolve: (String) -> URL,
        limitSeconds: Double? = nil
    ) throws -> AVAudioPCMBuffer {
        let sampleRate = AudioAssembly.format.sampleRate
        let audible = arrangement.lanes.filter(arrangement.isAudible)
        let end = min(arrangement.duration, limitSeconds ?? .greatestFiniteMagnitude)
        guard end > 0, audible.contains(where: { !$0.clips.isEmpty }) else { throw Failure.empty }
        let frames = max(1, Int((end * sampleRate).rounded(.up)))
        guard
            let mix = AVAudioPCMBuffer(
                pcmFormat: AudioAssembly.format, frameCapacity: AVAudioFrameCount(frames)),
            let target = mix.floatChannelData
        else { throw Failure.empty }
        mix.frameLength = AVAudioFrameCount(frames)
        for channel in 0..<2 {
            for index in 0..<frames { target[channel][index] = 0 }
        }

        for lane in audible {
            guard let laneBuffer = try renderLane(lane, frames: frames, resolve: resolve) else {
                continue
            }
            guard let source = laneBuffer.floatChannelData else { continue }
            for channel in 0..<2 {
                for index in 0..<frames {
                    target[channel][index] += source[channel][index]
                }
            }
        }
        applyGain(mix, arrangement.masterGain)
        if arrangement.limiter { applyLimiter(mix) }
        return mix
    }

    /// The master fader: one scale over the whole sum, so nothing per lane has to change.
    private static func applyGain(_ buffer: AVAudioPCMBuffer, _ gain: Double) {
        guard let data = buffer.floatChannelData, gain != 1 else { return }
        let scale = Float(gain.clamped(to: 0...2))
        let frames = Int(buffer.frameLength)
        for channel in 0..<Int(buffer.format.channelCount) {
            for index in 0..<frames { data[channel][index] *= scale }
        }
    }

    /// One lane on its own at the arrangement's full length, before the sum and the master, for a
    /// DAW hand-off: every stem starts at 0:00 and is as long as the song, so they line up when
    /// they are dropped in together.
    public static func renderLane(
        _ lane: Lane, duration: Double, resolve: (String) -> URL
    ) throws -> AVAudioPCMBuffer? {
        let frames = max(1, Int((duration * AudioAssembly.format.sampleRate).rounded(.up)))
        return try renderLane(lane, frames: frames, resolve: resolve)
    }

    /// One lane on its own, before the sum: clips placed, shaped, then the channel strip.
    private static func renderLane(
        _ lane: Lane, frames: Int, resolve: (String) -> URL
    ) throws -> AVAudioPCMBuffer? {
        let sampleRate = AudioAssembly.format.sampleRate
        guard
            let laneBuffer = AVAudioPCMBuffer(
                pcmFormat: AudioAssembly.format, frameCapacity: AVAudioFrameCount(frames)),
            let target = laneBuffer.floatChannelData
        else { return nil }
        laneBuffer.frameLength = AVAudioFrameCount(frames)
        for channel in 0..<2 {
            for index in 0..<frames { target[channel][index] = 0 }
        }
        var wrote = false

        for shaped in crossfaded(lane.clips) {
            let clip = shaped.clip
            let url = resolve(clip.file)
            guard let source = try? AudioAssembly.read(url) else {
                throw Failure.unreadable(url.path)
            }
            if clip.reversed { reverse(source) }
            guard let samples = source.floatChannelData else { continue }
            let available = Int(source.frameLength)
            let skip = max(0, Int((clip.offset * sampleRate).rounded()))
            let startFrame = max(0, Int((clip.start * sampleRate).rounded()))
            let wanted =
                clip.length.map { Int(($0 * sampleRate).rounded()) } ?? max(0, available - skip)
            let usable = max(0, min(wanted, available - skip))
            guard usable > 0, startFrame < frames else { continue }
            let count = min(usable, frames - startFrame)
            let fadeIn = max(0, Int((shaped.fadeIn * sampleRate).rounded()))
            let fadeOut = max(0, Int((shaped.fadeOut * sampleRate).rounded()))
            let gain = Float(max(0, clip.gain))
            // Equal-power pan keeps the centre at unity instead of dropping 3 dB.
            let angle = Float((clip.pan.clamped(to: -1...1) + 1) * .pi / 4)
            let leftGain = cos(angle) * gain
            let rightGain = sin(angle) * gain
            let channels = Int(source.format.channelCount)
            for frame in 0..<count {
                var envelope: Float = 1
                if fadeIn > 0, frame < fadeIn { envelope *= Float(frame) / Float(fadeIn) }
                if fadeOut > 0, frame >= count - fadeOut {
                    envelope *= Float(count - frame) / Float(max(1, fadeOut))
                }
                let left = samples[0][skip + frame] * envelope
                let right =
                    (channels > 1 ? samples[1][skip + frame] : samples[0][skip + frame]) * envelope
                target[0][startFrame + frame] += left * leftGain
                target[1][startFrame + frame] += right * rightGain
            }
            wrote = true
        }
        guard wrote else { return nil }

        let volume = Float(max(0, lane.volume))
        for channel in 0..<2 {
            for index in 0..<frames { target[channel][index] *= volume }
        }
        let angle = Float((lane.pan.clamped(to: -1...1) + 1) * .pi / 4)
        for index in 0..<frames {
            target[0][index] *= cos(angle)
            target[1][index] *= sin(angle)
        }
        apply(effects: lane.effects, to: laneBuffer)
        return laneBuffer
    }

    /// Clips that overlap on one lane are crossfaded over the overlap, so the join does not click;
    /// a fade the user already set is kept as it is (this is what remiqora's timeline engine does).
    static func crossfaded(_ clips: [Clip]) -> [(clip: Clip, fadeIn: Double, fadeOut: Double)] {
        let ordered = clips.filter { !$0.muted }.sorted { $0.start < $1.start }
        var shaped = ordered.map { (clip: $0, fadeIn: $0.fadeIn, fadeOut: $0.fadeOut) }
        for index in 0..<max(0, shaped.count - 1) {
            // shortcut: a clip with no length plays to the end of its source, which is only known
            // after reading the file, so its overlap is left alone.
            guard let length = shaped[index].clip.length else { continue }
            let overlap = shaped[index].clip.start + length - shaped[index + 1].clip.start
            guard overlap > 0 else { continue }
            if shaped[index].fadeOut == 0 { shaped[index].fadeOut = overlap }
            if shaped[index + 1].fadeIn == 0 { shaped[index + 1].fadeIn = overlap }
        }
        return shaped
    }

    private static func reverse(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        guard frames > 1 else { return }
        for channel in 0..<Int(buffer.format.channelCount) {
            var low = 0
            var high = frames - 1
            while low < high {
                let hold = data[channel][low]
                data[channel][low] = data[channel][high]
                data[channel][high] = hold
                low += 1
                high -= 1
            }
        }
    }

    /// The channel strip, in the order a desk runs it: crush and drive, then the three shelves,
    /// the compressor, the cuts with their resonance, chorus, delay, and a small room last.
    static func apply(effects: ChannelEffects, to buffer: AVAudioPCMBuffer) {
        guard !effects.isBypassed, let data = buffer.floatChannelData else { return }
        let sampleRate = AudioAssembly.format.sampleRate
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)

        if effects.bitcrush > 0 {
            let steps = Float(max(2, effects.bitcrush))
            for channel in 0..<channels {
                for index in 0..<frames {
                    data[channel][index] = (data[channel][index] * steps).rounded() / steps
                }
            }
        }
        if effects.drive > 1 {
            let drive = Float(effects.drive)
            for channel in 0..<channels {
                for index in 0..<frames {
                    data[channel][index] = tanh(data[channel][index] * drive) / tanh(drive)
                }
            }
        }
        // Shelves: the band split is two one-pole filters, so each gain touches only its band.
        if effects.lowGain != 0 || effects.midGain != 0 || effects.highGain != 0 {
            let low = Float(pow(10, effects.lowGain / 20))
            let mid = Float(pow(10, effects.midGain / 20))
            let high = Float(pow(10, effects.highGain / 20))
            let lowCoefficient = onePole(frequency: 250, sampleRate: sampleRate)
            let highCoefficient = onePole(frequency: 3000, sampleRate: sampleRate)
            for channel in 0..<channels {
                var lowState: Float = 0
                var highState: Float = 0
                for index in 0..<frames {
                    let sample = data[channel][index]
                    lowState += lowCoefficient * (sample - lowState)
                    highState += highCoefficient * (sample - highState)
                    let midBand = highState - lowState
                    data[channel][index] =
                        lowState * low + midBand * mid + (sample - highState) * high
                }
            }
        }
        if effects.ratio > 1 {
            let threshold = Float(pow(10, effects.threshold / 20))
            let ratio = Float(max(1, effects.ratio))
            // Restore half of what the ratio removes at full scale; restoring all of it would
            // make a squashed signal louder than the one that went in.
            let makeupDB = 0.5 * (1 - 1 / max(1, effects.ratio)) * max(0, -effects.threshold)
            let makeup = Float(pow(10, makeupDB / 20))
            for channel in 0..<channels {
                for index in 0..<frames {
                    let sample = data[channel][index]
                    let level = abs(sample)
                    guard level > threshold else { continue }
                    let compressed = threshold + (level - threshold) / ratio
                    data[channel][index] = sample.sign == .minus ? -compressed : compressed
                }
                if makeup > 1 {
                    for index in 0..<frames { data[channel][index] *= makeup }
                }
            }
        }
        if effects.lowCutHz > 0 {
            let coefficient = onePole(frequency: effects.lowCutHz, sampleRate: sampleRate)
            let emphasis = Float(max(0, min(1, effects.resonance))) * 0.6
            for channel in 0..<channels {
                var state: Float = 0
                for index in 0..<frames {
                    state += coefficient * (data[channel][index] - state)
                    // Feeding a little of the removed band back puts a bump on the corner.
                    data[channel][index] -= state * (1 - emphasis)
                }
            }
        }
        if effects.highCutHz > 0, effects.highCutHz < sampleRate / 2 {
            let coefficient = onePole(frequency: effects.highCutHz, sampleRate: sampleRate)
            let emphasis = Float(max(0, min(1, effects.resonance))) * 0.6
            for channel in 0..<channels {
                var state: Float = 0
                for index in 0..<frames {
                    state += coefficient * (data[channel][index] - state)
                    data[channel][index] = state * (1 + emphasis)
                }
            }
        }
        if effects.chorus > 0 {
            let wet = Float(min(1, max(0, effects.chorus)))
            // Two short modulated taps a few milliseconds apart is what a chorus is.
            let base = max(1, Int(0.012 * sampleRate))
            let swing = max(1, Int(0.004 * sampleRate))
            for channel in 0..<channels {
                var phase = 0.0
                let step = 2 * Double.pi * 0.6 / sampleRate
                for index in 0..<frames {
                    let tap = base + Int(Double(swing) * (0.5 + 0.5 * sin(phase)))
                    phase += step
                    guard index >= tap else { continue }
                    data[channel][index] += data[channel][index - tap] * wet * 0.5
                }
            }
        }
        if effects.delay > 0, effects.delaySeconds > 0 {
            let wet = Float(min(1, max(0, effects.delay)))
            let delayFrames = max(1, Int(effects.delaySeconds * sampleRate))
            for channel in 0..<channels {
                for index in stride(from: frames - 1, through: delayFrames, by: -1) {
                    data[channel][index] += data[channel][index - delayFrames] * wet * 0.6
                }
            }
        }
        if effects.reverb > 0 {
            let wet = Float(min(1, max(0, effects.reverb)))
            for channel in 0..<channels {
                let taps = [
                    Int(0.0297 * sampleRate), Int(0.0371 * sampleRate), Int(0.0411 * sampleRate),
                    Int(0.0437 * sampleRate),
                ]
                for tap in taps where tap < frames {
                    for index in stride(from: frames - 1, through: tap, by: -1) {
                        data[channel][index] += data[channel][index - tap] * wet * 0.25
                    }
                }
            }
        }
    }

    private static func onePole(frequency: Double, sampleRate: Double) -> Float {
        let value = 1 - exp(-2 * Double.pi * frequency / sampleRate)
        return Float(min(1, max(0.0001, value)))
    }

    /// Keeps the sum inside ±1 without squaring off the peaks.
    private static func applyLimiter(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        var peak: Float = 0
        for channel in 0..<channels {
            for index in 0..<frames {
                peak = max(peak, abs(data[channel][index]))
            }
        }
        guard peak > 0.999 else { return }
        let scale = 0.999 / peak
        for channel in 0..<channels {
            for index in 0..<frames { data[channel][index] *= scale }
        }
    }
}

extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
