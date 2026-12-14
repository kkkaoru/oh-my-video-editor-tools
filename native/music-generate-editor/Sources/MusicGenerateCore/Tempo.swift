import AVFoundation
import Foundation

/// Tempo work for the DAW: guessing a loop's BPM, and fitting it to the project's tempo without
/// changing its pitch.
public enum Tempo {
    /// The most likely tempo of `buffer`, from the autocorrelation of its onset energy.
    ///
    /// Returns nil when the signal has no clear pulse (a pad, a held chord), which is better
    /// than inventing a number the user would then trust.
    public static func detectBPM(_ buffer: AVAudioPCMBuffer, range: ClosedRange<Double> = 60...200)
        -> Double?
    {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return nil }
        let sampleRate = buffer.format.sampleRate
        let hop = max(1, Int(sampleRate / 200))
        let frames = Int(buffer.frameLength)
        let windows = frames / hop
        guard windows > 16 else { return nil }

        // Onset strength: the positive change in energy from one window to the next.
        var energy = [Float](repeating: 0, count: windows)
        for window in 0..<windows {
            var sum: Float = 0
            let start = window * hop
            for index in start..<min(frames, start + hop) { sum += data[0][index] * data[0][index] }
            energy[window] = sum
        }
        var onset = [Float](repeating: 0, count: windows)
        for window in 1..<windows {
            onset[window] = max(0, energy[window] - energy[window - 1])
        }

        // A pulse at lag L shows up as a peak of the autocorrelation at L and its multiples.
        let minLag = max(1, Int(60.0 / range.upperBound * 200))
        let maxLag = min(windows / 2, Int(60.0 / range.lowerBound * 200))
        guard maxLag > minLag else { return nil }
        var best: (lag: Int, score: Float) = (0, 0)
        for lag in minLag...maxLag {
            var score: Float = 0
            for index in 0..<(windows - lag) { score += onset[index] * onset[index + lag] }
            score /= Float(windows - lag)
            if score > best.score { best = (lag, score) }
        }
        guard best.score > 0 else { return nil }
        return 60.0 * 200.0 / Double(best.lag)
    }

    /// Time-stretches `buffer` by `ratio` (2 makes it twice as long) keeping the pitch.
    ///
    /// WSOLA: overlapping grains are laid down at the new spacing, and each grain is nudged to
    /// the offset that best continues the previous one, which is what stops the comb effect a
    /// plain overlap-add gives.
    public static func stretch(_ buffer: AVAudioPCMBuffer, ratio: Double)
        -> AVAudioPCMBuffer
    {
        guard ratio > 0, abs(ratio - 1) > 0.001, buffer.frameLength > 0,
            let source = buffer.floatChannelData
        else { return buffer }
        let sampleRate = buffer.format.sampleRate
        let channels = Int(buffer.format.channelCount)
        let inputFrames = Int(buffer.frameLength)
        let grain = max(256, Int(0.040 * sampleRate) & ~1)
        let half = grain / 2
        let search = max(8, Int(0.008 * sampleRate))
        let outputFrames = max(grain, Int(Double(inputFrames) * ratio))
        guard
            let output = AVAudioPCMBuffer(
                pcmFormat: buffer.format, frameCapacity: AVAudioFrameCount(outputFrames + grain)),
            let target = output.floatChannelData
        else { return buffer }
        for channel in 0..<channels {
            for index in 0..<Int(output.frameCapacity) { target[channel][index] = 0 }
        }

        // A Hann window summed at 50 % overlap adds back to one.
        var window = [Float](repeating: 0, count: grain)
        for index in 0..<grain {
            window[index] = Float(0.5 - 0.5 * cos(2 * Double.pi * Double(index) / Double(grain)))
        }

        var outIndex = 0
        var nominal = 0
        while outIndex < outputFrames {
            var offset = nominal
            if outIndex > 0 {
                // Pick the input offset whose start matches the grain already written.
                var bestOffset = nominal
                var bestScore = -Float.infinity
                let previous = max(0, outIndex - half)
                for candidate in max(0, nominal - search)...(nominal + search) {
                    guard candidate + half < inputFrames else { continue }
                    var score: Float = 0
                    for index in 0..<half {
                        score += source[0][candidate + index] * target[0][previous + index]
                    }
                    if score > bestScore {
                        bestScore = score
                        bestOffset = candidate
                    }
                }
                offset = bestOffset
            }
            let count = min(grain, inputFrames - offset, Int(output.frameCapacity) - outIndex)
            guard count > 0 else { break }
            for channel in 0..<channels {
                for index in 0..<count {
                    target[channel][outIndex + index] +=
                        source[channel][offset + index] * window[index]
                }
            }
            outIndex += half
            nominal += Int(Double(half) / ratio)
        }
        output.frameLength = AVAudioFrameCount(min(outputFrames, Int(output.frameCapacity)))
        return output
    }

    /// The stretch that makes a loop recorded at `source` sit on a `target` tempo.
    public static func ratio(source: Double, target: Double) -> Double {
        guard source > 0, target > 0 else { return 1 }
        return target / source
    }
}
