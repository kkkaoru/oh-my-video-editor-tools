import AVFoundation
import Foundation

/// Guesses the key a recording is in, from how much energy each pitch class carries.
///
/// Every semitone from C2 to C6 is measured with a Goertzel filter over short windows; the twelve
/// pitch classes are summed and compared with the major and minor profiles that Krumhansl
/// measured, and the best match wins. A recording with no tonal centre is reported as unknown
/// rather than forced into a key.
public enum KeyDetection {
    public struct Key: Hashable, Sendable, Codable {
        /// Pitch class of the tonic, 0 = C.
        public var tonic: Int
        public var isMinor: Bool

        public init(tonic: Int, isMinor: Bool) {
            self.tonic = ((tonic % 12) + 12) % 12
            self.isMinor = isMinor
        }

        public var name: String {
            let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
            return names[tonic] + (isMinor ? " minor" : " major")
        }
    }

    /// Krumhansl–Kessler profiles: how well each scale degree fits a key.
    private static let major: [Double] = [
        6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88,
    ]
    private static let minor: [Double] = [
        6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17,
    ]

    public static func detect(_ buffer: AVAudioPCMBuffer) -> Key? {
        let chroma = chromaOf(buffer)
        guard let chroma, chroma.reduce(0, +) > 0 else { return nil }
        var best: (key: Key, score: Double) = (Key(tonic: 0, isMinor: false), -.infinity)
        for tonic in 0..<12 {
            for isMinor in [false, true] {
                let profile = isMinor ? minor : major
                // Rotate the profile so its tonic sits on this pitch class.
                let rotated = (0..<12).map { profile[($0 - tonic + 12) % 12] }
                let score = correlation(chroma, rotated)
                if score > best.score { best = (Key(tonic: tonic, isMinor: isMinor), score) }
            }
        }
        // A weak match means the recording has no key worth naming.
        return best.score > 0.5 ? best.key : nil
    }

    /// Energy per pitch class over the whole buffer.
    public static func chromaOf(_ buffer: AVAudioPCMBuffer) -> [Double]? {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return nil }
        let rate = buffer.format.sampleRate
        let frames = Int(buffer.frameLength)
        let window = min(frames, Int(rate * 0.2))
        guard window > 256 else { return nil }
        let hops = max(1, min(64, frames / max(1, window / 2)))
        var chroma = [Double](repeating: 0, count: 12)
        for hop in 0..<hops {
            let start = (frames - window) * hop / max(1, hops - 1)
            for pitch in 36...84 {
                let frequency = 440.0 * pow(2.0, Double(pitch - 69) / 12)
                guard frequency < rate / 2.2 else { continue }
                let energy = goertzel(
                    data[0] + start, count: window, frequency: frequency, sampleRate: rate)
                chroma[pitch % 12] += energy
            }
        }
        return chroma
    }

    /// One bin of a DFT, without building a spectrum: the power at `frequency`.
    private static func goertzel(
        _ samples: UnsafePointer<Float>, count: Int, frequency: Double, sampleRate: Double
    ) -> Double {
        let omega = 2 * Double.pi * frequency / sampleRate
        let coefficient = 2 * cos(omega)
        var s1 = 0.0
        var s2 = 0.0
        for index in 0..<count {
            let s0 = Double(samples[index]) + coefficient * s1 - s2
            s2 = s1
            s1 = s0
        }
        return s1 * s1 + s2 * s2 - coefficient * s1 * s2
    }

    private static func correlation(_ a: [Double], _ b: [Double]) -> Double {
        let meanA = a.reduce(0, +) / Double(a.count)
        let meanB = b.reduce(0, +) / Double(b.count)
        var numerator = 0.0
        var sumA = 0.0
        var sumB = 0.0
        for index in a.indices {
            let da = a[index] - meanA
            let db = b[index] - meanB
            numerator += da * db
            sumA += da * da
            sumB += db * db
        }
        guard sumA > 0, sumB > 0 else { return 0 }
        return numerator / (sumA * sumB).squareRoot()
    }
}
