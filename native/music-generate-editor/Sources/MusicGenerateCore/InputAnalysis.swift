import AVFoundation
import Accelerate
import CoreGraphics
import Foundation
import ImageIO

/// Reads a picture or a recording and says what it sounds like, so ACE can be given a caption
/// for something that is not a written prompt.
///
/// Everything here is measured: mean colour and its spread for a picture, level and spectral
/// brightness for audio. Nothing is invented, and the measured words are appended to whatever
/// the person typed.
public enum InputAnalysis {
    public struct Result: Sendable {
        public let summary: String
        public let caption: String
        public let detail: [String]

        public init(summary: String, caption: String, detail: [String]) {
            self.summary = summary
            self.caption = caption
            self.detail = detail
        }
    }

    // MARK: Image

    /// Colour, brightness and texture of a picture, as words a music prompt can use.
    public static func describe(image url: URL) throws -> Result {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw CocoaError(.fileReadCorruptFile) }

        let size = 16
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        guard
            let context = CGContext(
                data: &pixels, width: size, height: size, bitsPerComponent: 8,
                bytesPerRow: size * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else { throw CocoaError(.fileReadCorruptFile) }
        context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))

        var red = 0.0
        var green = 0.0
        var blue = 0.0
        var saturation = 0.0
        var hueWeights: [Double] = Array(repeating: 0, count: 12)
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let r = Double(pixels[index]) / 255
            let g = Double(pixels[index + 1]) / 255
            let b = Double(pixels[index + 2]) / 255
            red += r
            green += g
            blue += b
            let high = max(r, g, b)
            let low = min(r, g, b)
            saturation += high - low
            guard high > 0.02 else { continue }
            var hue: Double
            if high == r {
                hue = (g - b) / (high - low == 0 ? 1 : high - low)
            } else if high == g {
                hue = 2 + (b - r) / (high - low == 0 ? 1 : high - low)
            } else {
                hue = 4 + (r - g) / (high - low == 0 ? 1 : high - low)
            }
            hue = (hue * 60).truncatingRemainder(dividingBy: 360)
            if hue < 0 { hue += 360 }
            hueWeights[min(11, Int(hue / 30))] += high - low
        }
        let count = Double(size * size)
        red /= count
        green /= count
        blue /= count
        saturation /= count
        let brightness = (0.2126 * red + 0.7152 * green + 0.0722 * blue)
        let dominant = hueWeights.enumerated().max { $0.element < $1.element }?.offset ?? 0
        let dominantHue = Double(dominant) * 30 + 15
        let grey = saturation < 0.05

        var words: [String] = []
        words.append(brightness < 0.25 ? "dark" : (brightness > 0.7 ? "bright" : "mid-tone"))
        if grey {
            words.append("monochrome")
        } else if saturation > 0.35 {
            words.append("vivid")
        } else {
            words.append("muted")
        }
        if !grey {
            switch dominantHue {
            case 330..<360, 0..<30: words.append("warm red")
            case 30..<70: words.append("golden")
            case 70..<160: words.append("green")
            case 160..<260: words.append("cool blue")
            default: words.append("violet")
            }
        }
        let instruments =
            grey
            ? "piano and strings"
            : (brightness < 0.3 ? "deep synth bass and pads" : "warm keys and light percussion")
        let summary = words.joined(separator: ", ")
        let caption = "\(summary) instrumental, \(instruments)"
        return Result(
            summary: summary,
            caption: caption,
            detail: [
                String(format: "brightness %.2f", brightness),
                String(format: "saturation %.2f", saturation),
                String(format: "dominant hue %.0f°", dominantHue),
                "\(image.width)×\(image.height)",
            ]
        )
    }

    // MARK: Audio

    /// Level, spectral brightness and duration of a recording.
    public static func describe(audio url: URL) throws -> Result {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let seconds = Double(file.length) / format.sampleRate
        let window = AVAudioFrameCount(min(file.length, Int64(format.sampleRate * 30)))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: window), window > 0
        else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try file.read(into: buffer)
        let frames = Int(buffer.frameLength)
        guard let channels = buffer.floatChannelData, frames > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }

        var sum = 0.0
        var crossings = 0
        var previous = 0.0
        for index in 0..<frames {
            let value = channels[0][index]
            sum += Double(value * value)
            if (value >= 0) != (previous >= 0) { crossings += 1 }
            previous = Double(value)
        }
        let rms = sqrt(sum / Double(frames))
        let zcr = Double(crossings) / Double(frames)
        let centroid = spectralCentroid(buffer)

        var words: [String] = []
        words.append(rms < 0.02 ? "quiet, gentle" : (rms > 0.18 ? "loud, energetic" : "mid level"))
        if centroid > 0 {
            words.append(
                centroid > 2600
                    ? "bright, treble-forward" : (centroid < 900 ? "warm, bass-heavy" : "balanced"))
        }
        if zcr > 0.15 { words.append("percussive") }
        let summary = words.joined(separator: ", ")
        let caption = "\(summary) instrumental, continuing the mood of the recording"
        return Result(
            summary: summary,
            caption: caption,
            detail: [
                String(format: "level %.1f dBFS", 20 * log10(max(rms, 1e-6))),
                String(format: "zero crossings %.3f", zcr),
                centroid > 0
                    ? String(format: "spectral centroid %.0f Hz", centroid)
                    : "spectral centroid n/a",
                String(format: "%.1f s", seconds),
            ]
        )
    }

    /// Energy-weighted mean frequency of the first 4096 samples, or 0 when it cannot be measured.
    private static func spectralCentroid(_ buffer: AVAudioPCMBuffer) -> Double {
        guard let channels = buffer.floatChannelData else { return 0 }
        let count = 4096
        guard buffer.frameLength >= AVAudioFrameCount(count) else { return 0 }
        var window = [Float](repeating: 0, count: count)
        vDSP_hann_window(&window, vDSP_Length(count), Int32(vDSP_HANN_NORM))
        var samples = [Float](repeating: 0, count: count)
        vDSP_vmul(channels[0], 1, window, 1, &samples, 1, vDSP_Length(count))

        var real = [Float](repeating: 0, count: count / 2)
        var imaginary = [Float](repeating: 0, count: count / 2)
        var magnitudes = [Float](repeating: 0, count: count / 2)
        let log2 = vDSP_Length(log2(Float(count)))
        guard let setup = vDSP_create_fftsetup(log2, FFTRadix(kFFTRadix2)) else { return 0 }
        defer { vDSP_destroy_fftsetup(setup) }
        real.withUnsafeMutableBufferPointer { realPointer in
            imaginary.withUnsafeMutableBufferPointer { imaginaryPointer in
                var split = DSPSplitComplex(
                    realp: realPointer.baseAddress!, imagp: imaginaryPointer.baseAddress!)
                samples.withUnsafeBufferPointer { pointer in
                    pointer.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: count / 2)
                    { complex in
                        vDSP_ctoz(complex, 2, &split, 1, vDSP_Length(count / 2))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2, FFTDirection(FFT_FORWARD))
                vDSP_zvabs(&split, 1, &magnitudes, 1, vDSP_Length(count / 2))
            }
        }
        let rate = buffer.format.sampleRate
        var weighted = 0.0
        var total = 0.0
        for index in 1..<(count / 2) {
            let frequency = Double(index) * rate / Double(count)
            let energy = Double(magnitudes[index])
            weighted += frequency * energy
            total += energy
        }
        return total > 0 ? weighted / total : 0
    }
}
