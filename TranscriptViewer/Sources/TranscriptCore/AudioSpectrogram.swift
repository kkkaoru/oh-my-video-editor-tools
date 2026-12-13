import AVFoundation
import Accelerate
import Foundation

/// A movie's audio as a time-ordered spectrogram: the frequency content of the same seconds the
/// waveform shows, so a window can draw both on one time axis (user, 2026-12-13).
public enum AudioSpectrogram {
    /// Columns a second. A zoomed window shows a tenth of a second of speech across a few hundred
    /// points, so this is fine enough that the drawing never stretches one column over many pixels
    /// (user, 2026-12-13: the detail was too coarse; 2026-12-13: 100 was still too coarse at the
    /// top of the zoom, so it is 200).
    public static let framesPerSecond = 200
    /// Bands a column, log-spaced: speech reads without a legend, and 128 of them resolve a vowel's
    /// formants at the window's height (user, 2026-12-13: 64 was too coarse).
    public static let bandCount = 128
    /// The measured rate: half of it is the top frequency the display can show. 16 kHz reaches
    /// past the fricatives 8 kHz cut off.
    static let rate = 16_000.0
    /// Samples a column: 1024 halves the bin width to 7.8 Hz, so 128 log bands carry real detail
    /// instead of repeating one bin's peak (measured 2026-12-13).
    static let windowSize = 1_024
    /// The artifact's version: a coarser measurement is a different file, never drawn as if it
    /// held this one's detail.
    static let magic = "RSPS3"

    /// `10 ** (dBFS / 10)` by stored level: the envelope sums a band per stored value, and a
    /// 2 h 49 m delivery is 260 M of them (measured 2026-12-13).
    static let powerByLevel: [Double] = (0...255).map { pow(10, Double($0 - 128) / 10) }

    public struct Result: Sendable {
        public let bands: Int
        public let framesPerSecond: Int
        public let duration: Double
        /// dBFS per band, one column after another, exactly as the artifact holds it: int8 halves
        /// a long delivery's cost and is the measured precision. The mapped file is kept as it is
        /// rather than copied into an array: a 2 h 49 m delivery is 260 M levels, and copying them
        /// stalled the window for 2 s on open (measured 2026-12-13).
        let bytes: Data

        /// The levels as an array: for a test's few values, never for a whole delivery.
        public var levels: [Int8] { bytes.map { Int8(bitPattern: $0) } }

        /// The byte of level `index`. A slice of a `Data` keeps the parent's indices, so the
        /// artifact's first level is at `startIndex`, not 0 (measured 2026-12-13: reading it as 0
        /// trapped).
        private func byte(_ index: Int) -> UInt8 { bytes[bytes.startIndex + index] }

        public var columns: Int { bands > 0 ? bytes.count / bands : 0 }

        init(bands: Int, framesPerSecond: Int, duration: Double, levels: [Int8]) {
            self.init(
                bands: bands, framesPerSecond: framesPerSecond, duration: duration,
                bytes: Data(levels.map { UInt8(bitPattern: $0) }))
        }

        init(bands: Int, framesPerSecond: Int, duration: Double, bytes: Data) {
            self.bands = bands
            self.framesPerSecond = framesPerSecond
            self.duration = duration
            self.bytes = bytes
        }

        /// The column holding `seconds`, clamped into the measured span.
        public func column(at seconds: Double) -> Int {
            guard columns > 0 else { return 0 }
            return min(columns - 1, max(0, Int(seconds * Double(framesPerSecond))))
        }

        public func level(column: Int, band: Int) -> Float {
            guard bands > 0, column >= 0, column < columns, band >= 0, band < bands else {
                return -100
            }
            return Float(Int8(bitPattern: byte(column * bands + band)))
        }

        /// The column's mean level: the loudest band alone saturates, because speech fills one band
        /// the whole time (measured 2026-12-13: a solid block instead of a waveform).
        public func loudness(column: Int) -> Float {
            guard column >= 0, column < columns else { return -100 }
            var power: Double = 0
            let table = AudioSpectrogram.powerByLevel
            for index in (column * bands)..<((column + 1) * bands) {
                power += table[Int(Int8(bitPattern: byte(index))) + 128]
            }
            guard power > 0 else { return -100 }
            return Float(min(0, max(-100, 10 * log10(power / Double(bands)))))
        }

        /// The loudest band of a column: what the waveform strip beside the spectrogram draws.
        public func peak(column: Int) -> Float {
            guard column >= 0, column < columns else { return -100 }
            var peak: Float = -100
            for band in 0..<bands {
                peak = max(peak, Float(Int8(bitPattern: byte(column * bands + band))))
            }
            return peak
        }
    }

    /// Measures `movie`'s audio track as a spectrogram. Nil when the movie has no readable audio.
    ///
    /// Processing writes the same numbers beside a delivery (`.spectrum.bin`, see
    /// `src/replay/audio_spectrum.py`), and that artifact is read first: a delivery is opened many
    /// times but measured once (user, 2026-12-13).
    public static func measure(
        of movie: URL, framesPerSecond: Int = framesPerSecond, bands: Int = bandCount
    ) async -> Result? {
        if let stored = stored(beside: movie), stored.bands == bands,
            stored.framesPerSecond == framesPerSecond
        {
            return stored
        }
        guard let measured = await analyze(of: movie, framesPerSecond: framesPerSecond, bands: bands)
        else { return nil }
        // A delivery nobody has measured yet is measured here and written back, so the next window
        // reads it instead of decoding the audio again (user, 2026-12-13).
        store(measured, beside: movie)
        return measured
    }

    /// Writes `result` beside `movie` in the artifact's layout, atomically, and gives up quietly on
    /// a volume that cannot take it: the window still draws what it measured.
    static func store(_ result: Result, beside movie: URL) {
        let name = movie.deletingPathExtension().lastPathComponent + ".spectrum.bin"
        let url = movie.deletingLastPathComponent().appending(path: name)
        var raw = Data(magic.utf8)
        // UInt16, as the header declares and `stored(beside:)` reads: writing UInt32 here made
        // every artifact this app wrote unreadable, so a delivery was re-analysed on every open
        // (measured 2026-12-13: a 2 h 49 m movie's artifact read back as 0 bands).
        for value in [UInt16(result.framesPerSecond), UInt16(result.bands)] {
            withUnsafeBytes(of: value.littleEndian) { raw.append(contentsOf: $0) }
        }
        raw.append(contentsOf: withUnsafeBytes(of: UInt32(result.columns).littleEndian) { Array($0) })
        raw.append(
            contentsOf: withUnsafeBytes(of: Float(result.duration).bitPattern.littleEndian) {
                Array($0)
            })
        // The levels are appended once, from the bytes already in hand: appending 260 M of them
        // one at a time reallocated the whole buffer as it grew.
        raw.append(result.bytes)
        try? raw.write(to: url, options: .atomic)
    }

    /// The artifact processing wrote beside `movie`, when it is there and well-formed.
    public static func stored(beside movie: URL) -> Result? {
        let name = movie.deletingPathExtension().lastPathComponent + ".spectrum.bin"
        let url = movie.deletingLastPathComponent().appending(path: name)
        guard let raw = try? Data(contentsOf: url, options: .mappedIfSafe), raw.count >= 17,
            raw.prefix(5) == Data(magic.utf8)
        else { return nil }
        let fps = Int(raw[5]) | Int(raw[6]) << 8
        let bands = Int(raw[7]) | Int(raw[8]) << 8
        let columns = raw[9..<13].reversed().reduce(0) { $0 << 8 | Int($1) }
        let duration = Double(Float(bitPattern: raw[13..<17].reversed().reduce(0) { $0 << 8 | UInt32($1) }))
        guard fps > 0, bands > 0, columns > 0, duration > 0,
            raw.count >= 17 + columns * bands
        else { return nil }
        // `Data` over the same mapping: slicing does not copy, so opening a delivery reads its
        // header and a few visible columns rather than the whole artifact.
        return Result(
            bands: bands, framesPerSecond: fps, duration: duration,
            bytes: raw[17..<(17 + columns * bands)])
    }

    /// Reads and analyses the audio, column by column.
    static func analyze(
        of movie: URL, framesPerSecond: Int, bands: Int
    ) async -> Result? {
        guard framesPerSecond > 0,
            let analyzer = Analyzer(size: windowSize, rate: rate, bands: bands)
        else { return nil }
        let asset = AVURLAsset(url: movie)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
            let duration = try? await asset.load(.duration).seconds,
            duration.isFinite, duration > 0
        else { return nil }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }

        let hop = max(1, Int((rate / Double(framesPerSecond)).rounded()))
        var pending = [Float]()
        pending.reserveCapacity(1 << 16)
        var consumed = 0
        var column = [Float](repeating: 0, count: analyzer.size)
        var levels = [Int8]()
        while let sample = output.copyNextSampleBuffer() {
            if Task.isCancelled {
                reader.cancelReading()
                return nil
            }
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            let count = length / MemoryLayout<Float>.size
            guard count > 0 else { continue }
            var chunk = [Float](repeating: 0, count: count)
            let status = chunk.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(
                    block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
            }
            guard status == kCMBlockBufferNoErr else { continue }
            pending.append(contentsOf: chunk)
            while pending.count - consumed >= hop {
                let available = min(analyzer.size, pending.count - consumed)
                for index in 0..<available { column[index] = pending[consumed + index] }
                for index in available..<analyzer.size { column[index] = 0 }
                levels.append(contentsOf: analyzer.levels(column))
                consumed += hop
            }
            // Compacting rarely keeps the copy per column off the total.
            if consumed > 1 << 20 {
                pending.removeFirst(consumed)
                consumed = 0
            }
        }
        guard !levels.isEmpty else { return nil }
        return Result(
            bands: bands, framesPerSecond: framesPerSecond, duration: duration, levels: levels)
    }

    /// One column at a time: the FFT setup and the band edges are made once for a whole movie.
    final class Analyzer {
        let size: Int
        private let setup: FFTSetup
        private let log2n: vDSP_Length
        private let window: [Float]
        private let edges: [Int]
        private let bands: Int

        init?(size: Int = 512, rate: Double, bands: Int) {
            guard bands > 0, size >= 32, size & (size - 1) == 0, rate > 0 else { return nil }
            log2n = vDSP_Length(log2(Double(size)))
            guard let made = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
                return nil
            }
            setup = made
            self.size = size
            self.bands = bands
            var window = [Float](repeating: 0, count: size)
            vDSP_hann_window(&window, vDSP_Length(size), Int32(vDSP_HANN_DENORM))
            self.window = window
            // Log-spaced band edges over the bins a person hears speech in.
            let nyquist = rate / 2
            let low = 60.0
            let high = min(nyquist, 7_000)
            let bins = size / 2
            var edges = [Int]()
            for band in 0...bands {
                let frequency = low * pow(high / low, Double(band) / Double(bands))
                let bin = Int((frequency / nyquist * Double(bins)).rounded())
                edges.append(min(bins - 1, max(1, bin)))
            }
            self.edges = edges
        }

        deinit { vDSP_destroy_fftsetup(setup) }

        /// `bands` dBFS values for `size` mono samples.
        func levels(_ samples: [Float]) -> [Int8] {
            var windowed = [Float](repeating: 0, count: size)
            vDSP_vmul(samples, 1, window, 1, &windowed, 1, vDSP_Length(size))
            var real = [Float](repeating: 0, count: size / 2)
            var imag = [Float](repeating: 0, count: size / 2)
            var power = [Float](repeating: 0, count: size / 2)
            real.withUnsafeMutableBufferPointer { realBuffer in
                imag.withUnsafeMutableBufferPointer { imagBuffer in
                    var split = DSPSplitComplex(
                        realp: realBuffer.baseAddress!, imagp: imagBuffer.baseAddress!)
                    windowed.withUnsafeBufferPointer { samples in
                        samples.baseAddress!.withMemoryRebound(
                            to: DSPComplex.self, capacity: size / 2
                        ) {
                            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(size / 2))
                        }
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(size / 2))
                }
            }
            // A full-scale sine then reads about 0 dB, so the display's floor is a real silence.
            let offset = 20 * log10(Double(size) / 4)
            var levels = [Int8](repeating: -100, count: bands)
            for band in 0..<bands {
                let lower = edges[band]
                let upper = max(lower + 1, edges[band + 1])
                var peak: Float = 0
                for bin in lower..<min(upper, power.count) { peak = max(peak, power[bin]) }
                guard peak > 0 else { continue }
                let decibels = 10 * log10(Double(peak)) - offset
                levels[band] = Int8(min(0, max(-100, decibels)).rounded())
            }
            return levels
        }
    }
}
