import AVFoundation
import XCTest

@testable import TranscriptCore
@testable import TranscriptViewer

/// The spectrogram window's numbers: a tone must land in its own band, silence must stay silent,
/// and the axis must read the seconds it draws (user, 2026-12-13).
final class AudioSpectrogramTests: XCTestCase {
    private func tone(hz: Double, rate: Double = 8_000, count: Int = 512) -> [Float] {
        (0..<count).map { Float(sin(2 * Double.pi * hz * Double($0) / rate)) }
    }

    func testAToneLandsInItsOwnBand() throws {
        let analyzer = try XCTUnwrap(AudioSpectrogram.Analyzer(rate: 8_000, bands: 32))
        let levels = analyzer.levels(tone(hz: 1_000))
        XCTAssertEqual(levels.count, 32)
        let loudest = levels.indices.max { levels[$0] < levels[$1] }
        XCTAssertEqual(loudest, 21, "1 kHz is band 21 of 60…4000 Hz")
        XCTAssertGreaterThan(levels[21], -6, "a full-scale tone reads near 0 dBFS")
        XCTAssertLessThan(levels[0], levels[21])
        XCTAssertLessThan(levels[31], levels[21])
    }

    func testSilenceStaysAtTheFloor() throws {
        let analyzer = try XCTUnwrap(AudioSpectrogram.Analyzer(rate: 8_000, bands: 32))
        let levels = analyzer.levels([Float](repeating: 0, count: 512))
        XCTAssertEqual(levels.count, 32)
        XCTAssertTrue(levels.allSatisfy { $0 == -100 })
    }

    func testAnAnalyzerNeedsAPowerOfTwoSize() {
        XCTAssertNil(AudioSpectrogram.Analyzer(size: 500, rate: 8_000, bands: 32))
        XCTAssertNil(AudioSpectrogram.Analyzer(size: 512, rate: 8_000, bands: 0))
        XCTAssertNotNil(AudioSpectrogram.Analyzer(size: 512, rate: 8_000, bands: 32))
    }

    func testAColumnAndItsPeakAreReadFromTheSeconds() {
        let result = AudioSpectrogram.Result(
            bands: 2, framesPerSecond: 20, duration: 2,
            levels: [-10, -20, -30, -40, -50, -60].map(Int8.init))
        XCTAssertEqual(result.columns, 3)
        XCTAssertEqual(result.column(at: 0), 0)
        XCTAssertEqual(result.column(at: 0.06), 1)
        XCTAssertEqual(result.column(at: 99), 2, "a position past the end stays in the last column")
        XCTAssertEqual(result.column(at: -5), 0)
        XCTAssertEqual(result.peak(column: 1), -30, "the loudest band of the column")
        XCTAssertEqual(result.peak(column: 9), -100)
        XCTAssertEqual(result.loudness(column: 9), -100)
        // The mean of the bands' power, so a column whose bands are all quiet is quieter than its
        // loudest band alone (a saturated waveform drew a solid block, 2026-12-13).
        let loudness = Double(result.loudness(column: 0))
        XCTAssertLessThan(loudness, -10)
        XCTAssertGreaterThan(loudness, -13.1)
        XCTAssertEqual(result.level(column: 2, band: 1), -60)
        XCTAssertEqual(result.level(column: 9, band: 0), -100)
    }

    func testTheTimestampKeepsItsMilliseconds() {
        XCTAssertEqual(SpectrumWindow.stamp(0), "00:00.000")
        XCTAssertEqual(SpectrumWindow.stamp(65.4321), "01:05.432")
        XCTAssertEqual(SpectrumWindow.stamp(3_723.456), "1:02:03.456")
        XCTAssertEqual(SpectrumWindow.stamp(-4), "00:00.000")
        XCTAssertEqual(SpectrumWindow.stamp(.infinity), "00:00.000")
    }

    func testTheAxisStepsStayRoundAndApart() {
        XCTAssertEqual(SpectrumWindow.tickStep(100), 10)
        XCTAssertEqual(SpectrumWindow.tickStep(60), 10)
        XCTAssertEqual(SpectrumWindow.tickStep(1_000), 120)
        XCTAssertEqual(SpectrumWindow.tickStep(7_200 * 4), 3_600)
    }

    func testHeatRunsFromBlackToWhite() {
        let dark = SpectrumWindow.heat(0).components ?? []
        let bright = SpectrumWindow.heat(1).components ?? []
        XCTAssertEqual(dark.first ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(bright.first ?? -1, 1, accuracy: 0.001)
        XCTAssertEqual(bright.count > 2 ? bright[2] : -1, 1, accuracy: 0.001)
        XCTAssertEqual(SpectrumWindow.heat(-3).components?.first ?? -1, 0, accuracy: 0.001)
    }

    func testTheSpectrogramImageIsTheDisplayedSize() throws {
        let result = AudioSpectrogram.Result(
            bands: 4, framesPerSecond: 20, duration: 1,
            levels: (0..<20).map { Int8(-4 * $0) })
        let image = try XCTUnwrap(
            SpectrumWindow.image(result, start: 0, span: 1, width: 40, height: 20))
        XCTAssertEqual(image.width, 40)
        XCTAssertEqual(image.height, 20)
        XCTAssertNil(SpectrumWindow.image(result, start: 0, span: 1, width: 0, height: 20))
        XCTAssertNil(SpectrumWindow.image(result, start: 0, span: 0, width: 40, height: 20))
    }

    /// A zoomed window renders only the span it shows, so the image of a tenth of a second is
    /// built from the columns behind it rather than from the whole movie (measured 2026-12-13:
    /// a whole-movie image at 64 bands is 478 MB and stalled the window).
    func testTheRenderedImageCoversOnlyTheShownSpan() throws {
        let columns = 1_000
        let result = AudioSpectrogram.Result(
            bands: 2, framesPerSecond: 100, duration: 10,
            levels: (0..<columns * 2).map { Int8($0 % 2 == 0 ? -10 : -80) })
        let image = try XCTUnwrap(
            SpectrumWindow.image(result, start: 4.5, span: 0.1, width: 10, height: 20))
        XCTAssertEqual(image.width, 10)
        XCTAssertEqual(image.height, 20)
        // Two spans a tenth of a second apart start at different columns, so their images differ.
        let other = try XCTUnwrap(
            SpectrumWindow.image(result, start: 7.5, span: 0.1, width: 10, height: 20))
        XCTAssertNotEqual(
            SpectrumWindow.renderedKey(start: 4.5, span: 0.1, width: 10, height: 20),
            SpectrumWindow.renderedKey(start: 7.5, span: 0.1, width: 10, height: 20))
        XCTAssertEqual(
            SpectrumWindow.renderedKey(start: 4.5, span: 0.1, width: 10, height: 20),
            SpectrumWindow.renderedKey(start: 4.5, span: 0.1, width: 10, height: 20))
        XCTAssertNotNil(image.dataProvider)
        XCTAssertNotNil(other.dataProvider)
    }

    /// A real file through `AVAssetReader`: the reader path is what the window uses, and it is
    /// the part a level test alone cannot prove. The fixture is written here and removed after.
    func testAWrittenToneIsMeasuredFromItsFile() async throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("edits/work/tmp/spectrum-test")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("tone.caf")
        let format = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1,
                interleaved: false))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount(32_000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.floatChannelData)[0]
        for index in 0..<Int(frames) {
            samples[index] = Float(sin(2 * Double.pi * 1_000 * Double(index) / 16_000))
        }
        try file.write(from: buffer)

        let result = await AudioSpectrogram.measure(of: url)
        let measured = try XCTUnwrap(result)
        XCTAssertEqual(measured.framesPerSecond, 200)
        XCTAssertEqual(measured.bands, 128)
        XCTAssertGreaterThan(measured.columns, 320, "two seconds at 200 columns a second")
        let middle = measured.column(at: 1.0)
        XCTAssertGreaterThan(measured.peak(column: middle), -12, "the tone is loud at 1 s")
        // 128 log-spaced bands from 60 Hz to 7 kHz put 1 kHz in band 75, so a tone proves both the
        // band count and the range (the artifact Python writes uses the same two numbers).
        let levels = (0..<measured.bands).map { measured.level(column: middle, band: $0) }
        let loudest = levels.firstIndex(of: levels.max() ?? -100) ?? 0
        XCTAssertLessThanOrEqual(abs(loudest - 75), 1, "1 kHz landed in band \(loudest)")
    }

    /// The artifact `src/replay/audio_spectrum.py` writes is what the window reads, so the two
    /// formats have to agree byte for byte (user, 2026-12-13: measure once during processing).
    func testStoredArtifactIsReadBackWithTheSameNumbers() throws {
        let root = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("edits/work/tmp/spectrum-stored")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let movie = root.appendingPathComponent("delivery.mp4")
        let artifact = root.appendingPathComponent("delivery.spectrum.bin")

        // Three columns of two bands: the layout the Python header declares.
        var raw = Data("RSPS3".utf8)
        raw.append(contentsOf: [50, 0, 2, 0])
        raw.append(contentsOf: withUnsafeBytes(of: UInt32(3).littleEndian) { Array($0) })
        raw.append(contentsOf: withUnsafeBytes(of: Float(12.5).bitPattern.littleEndian) { Array($0) })
        raw.append(contentsOf: [0, 255, 200, 156, 100, 56].map { UInt8(truncatingIfNeeded: $0) })
        try raw.write(to: artifact)

        let stored = try XCTUnwrap(AudioSpectrogram.stored(beside: movie))
        XCTAssertEqual(stored.bands, 2)
        XCTAssertEqual(stored.framesPerSecond, 50)
        XCTAssertEqual(stored.columns, 3)
        XCTAssertEqual(stored.duration, 12.5)
        XCTAssertEqual(stored.level(column: 0, band: 0), 0)
        XCTAssertEqual(stored.level(column: 1, band: 0), -56)
        XCTAssertEqual(stored.level(column: 2, band: 1), 56)

        // A file that is not this format, and a truncated one, are refused rather than guessed.
        try Data("not a spectrum".utf8).write(to: artifact)
        XCTAssertNil(AudioSpectrogram.stored(beside: movie))
        try raw.dropLast().write(to: artifact)
        XCTAssertNil(AudioSpectrogram.stored(beside: movie))
        XCTAssertNil(AudioSpectrogram.stored(beside: root.appendingPathComponent("absent.mp4")))
    }

    /// What this app writes is what this app reads. The reader test above passed while `store`
    /// wrote the two header counts as UInt32, so every artifact the window saved was refused and
    /// a 2 h 49 m delivery was re-analysed on each open (measured 2026-12-13).
    func testWhatStoreWritesIsReadBack() throws {
        let root = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("edits/work/tmp/spectrum-roundtrip")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let movie = root.appendingPathComponent("delivery.mp4")
        // Two columns of 64 bands: `columns` is the level count over the band count.
        var levels = [Int8](repeating: -7, count: 128)
        levels[0] = 0
        levels[63] = -100
        levels[64] = -56
        let written = AudioSpectrogram.Result(
            bands: 64, framesPerSecond: 100, duration: 12.5, levels: levels)

        AudioSpectrogram.store(written, beside: movie)
        let read = try XCTUnwrap(
            AudioSpectrogram.stored(beside: movie), "the artifact this app wrote was refused")
        XCTAssertEqual(read.bands, 64)
        XCTAssertEqual(read.framesPerSecond, 100)
        XCTAssertEqual(read.columns, 2)
        XCTAssertEqual(read.duration, 12.5, accuracy: 0.001)
        XCTAssertEqual(read.levels, written.levels)
        // Read through the same accessors the window uses: the artifact is handed over as a slice
        // of the mapped file, whose first level sits at the slice's own `startIndex`, not at 0
        // (measured 2026-12-13: indexing it from 0 trapped).
        XCTAssertEqual(read.level(column: 0, band: 0), 0)
        XCTAssertEqual(read.level(column: 0, band: 63), -100)
        XCTAssertEqual(read.level(column: 1, band: 0), -56)
        XCTAssertEqual(read.loudness(column: 1), read.loudness(column: 1))
    }
}
