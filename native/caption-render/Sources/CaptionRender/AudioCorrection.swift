import AVFoundation
import Accelerate
import Foundation
import MediaToolbox

/// Settings for the report-driven voice correction shared by playback and export.
///
/// The source report measures two defects: speech clipping at 0 dBFS, and a robotic timbre in
/// which 2-5 kHz is boosted by about 15 dB while 6 kHz and above drops by about 23 dB whenever
/// dynamic noise suppression misfires. The correction is generic: it detects voiced frames whose
/// own 2-5 kHz / body ratio and 6-9 kHz / 3.5-5.5 kHz cliff exceed the recording's adaptive
/// baseline, then dynamically cuts the harsh mid band, restores air, and limits the output below
/// the ceiling. Disabled, every sample passes through untouched.
public struct AudioCorrectionConfiguration: Equatable, Sendable {
  public var isEnabled: Bool
  /// Most attenuation applied to the harsh 2-5 kHz band, in dB.
  public var maxMidReductionDB: Double
  /// Most boost applied to the hollowed 6-9 kHz band, in dB.
  public var maxAirRestoreDB: Double
  /// Output peak ceiling, in dBFS, so the correction cannot create new clipping.
  public var limiterCeilingDB: Double

  public init(
    isEnabled: Bool = true,
    maxMidReductionDB: Double = 20.0,
    maxAirRestoreDB: Double = 10.0,
    limiterCeilingDB: Double = -1.0
  ) {
    self.isEnabled = isEnabled
    self.maxMidReductionDB = max(0, maxMidReductionDB)
    self.maxAirRestoreDB = max(0, maxAirRestoreDB)
    self.limiterCeilingDB = min(0, limiterCeilingDB)
  }
}

/// Counters and the last frame's measurements, for tests and offline verification.
public struct AudioCorrectionReport: Equatable, Sendable {
  public var blocks = 0
  public var voicedBlocks = 0
  public var roboticBlocks = 0
  public var lastMidRelDB = 0.0
  public var lastCliffDB = 0.0
  public var lastHarmonicity = 0.0
  public var lastMidGainDB = 0.0
  public var lastAirGainDB = 0.0
  public var minMidGainDB = 0.0
  public var maxAirGainDB = 0.0
  public var maxMidExcessDB = 0.0
  public var maxCliffExcessDB = 0.0
}

/// A biquad section in transposed direct form II.
private struct Biquad {
  var b0: Double = 1
  var b1: Double = 0
  var b2: Double = 0
  var a1: Double = 0
  var a2: Double = 0
  var z1: Double = 0
  var z2: Double = 0

  init() {}

  init(b0: Double, b1: Double, b2: Double, a0: Double, a1: Double, a2: Double) {
    self.b0 = b0 / a0
    self.b1 = b1 / a0
    self.b2 = b2 / a0
    self.a1 = a1 / a0
    self.a2 = a2 / a0
  }

  static func bandPass(center: Double, q: Double, sampleRate: Double) -> Biquad {
    let frequency = min(center, sampleRate * 0.45)
    let w0 = 2 * Double.pi * frequency / sampleRate
    let alpha = sin(w0) / (2 * max(q, 0.1))
    let cosine = cos(w0)
    return Biquad(
      b0: alpha, b1: 0, b2: -alpha, a0: 1 + alpha, a1: -2 * cosine, a2: 1 - alpha)
  }

  static func peaking(center: Double, q: Double, gainDB: Double, sampleRate: Double) -> Biquad {
    let frequency = min(center, sampleRate * 0.45)
    let w0 = 2 * Double.pi * frequency / sampleRate
    let alpha = sin(w0) / (2 * max(q, 0.1))
    let a = pow(10, gainDB / 40)
    let cosine = cos(w0)
    return Biquad(
      b0: 1 + alpha * a, b1: -2 * cosine, b2: 1 - alpha * a,
      a0: 1 + alpha / a, a1: -2 * cosine, a2: 1 - alpha / a)
  }

  mutating func update(_ other: Biquad) {
    b0 = other.b0
    b1 = other.b1
    b2 = other.b2
    a1 = other.a1
    a2 = other.a2
  }

  mutating func process(_ x: Double) -> Double {
    let y = b0 * x + z1
    z1 = b1 * x - a1 * y + z2
    z2 = b2 * x - a2 * y
    return y
  }
}

/// Streaming, zero-latency voice correction. Feed interleaved Float32 frames in playback order;
/// the output has exactly the same frame count and is written in place.
public final class AudioCorrectionProcessor {
  public var configuration: AudioCorrectionConfiguration
  public private(set) var report = AudioCorrectionReport()
  private let sampleRate: Double
  private let channels: Int
  private let blockSize: Int
  private let decimateFactor: Int

  // Analysis uses a recent mono window FFT so the bands do not leak into each other.
  private var monoHistory: [Float]
  private var monoHistoryIndex = 0
  private var monoHistoryFilled = 0
  private let fftSize = 1_024
  private let halfFFT = 512
  private let fft: vDSP.FFT<DSPSplitComplex>?
  private let hannWindow: [Float]
  private var fftInput: [Float]
  private var fftReal: [Float]
  private var fftImag: [Float]

  // Correction filters run per channel.
  private var midCut: [Biquad]
  private var airBoost: [Biquad]

  // Per-block analysis accumulators.
  private var blockFrames = 0
  private var monoPower = 0.0

  // Decimated mono history for harmonicity.
  private var decimateSum = 0.0
  private var decimateCount = 0
  private var history: [Double]
  private var historyIndex = 0
  private var historyFilled = 0
  private let historyCapacity: Int

  // Adaptive recording baseline and smoothed correction gains.
  private var baselineMidRelDB = -22.0
  private var baselineCliffDB = 20.0
  private var smoothedMidDB = 0.0
  private var smoothedAirDB = 0.0
  private var holdBlocks = 0
  private var heldMidDB = 0.0
  private var heldAirDB = 0.0
  private let baselineAlpha = 0.0005
  private let midMarginDB = 10.0
  private let cliffMarginDB = 4.0
  private let minimumMidRelDB = -10.0
  private let minimumCliffDB = 20.0
  private let extremeMidExcessDB = 5.0
  private let voicedHarmonicity = 0.70
  private let extremeHarmonicity = 0.85
  private let minimumAudibleDB = -45.0
  private let midRatio = 0.85

  // Limiter state.
  private var limiterGain = 1.0
  private let limiterCeiling: Double
  private let limiterRelease: Double

  public init(
    sampleRate: Double, channels: Int,
    configuration: AudioCorrectionConfiguration = AudioCorrectionConfiguration()
  ) {
    self.configuration = configuration
    self.sampleRate = max(8_000, sampleRate)
    self.channels = max(1, channels)
    self.blockSize = max(1, Int((self.sampleRate * 0.01).rounded()))
    self.decimateFactor = max(1, Int((self.sampleRate / 12_000).rounded()))
    let rate = self.sampleRate
    self.monoHistory = Array(repeating: 0, count: 2_048)
    self.fft = vDSP.FFT(log2n: 10, radix: .radix2, ofType: DSPSplitComplex.self)
    self.hannWindow = vDSP.window(
      ofType: Float.self, usingSequence: .hanningDenormalized, count: 1_024, isHalfWindow: false)
    self.fftInput = Array(repeating: 0, count: 1_024)
    self.fftReal = Array(repeating: 0, count: 512)
    self.fftImag = Array(repeating: 0, count: 512)
    self.midCut = Array(repeating: Biquad(), count: self.channels)
    self.airBoost = Array(repeating: Biquad(), count: self.channels)
    self.historyCapacity = 512
    self.history = Array(repeating: 0, count: self.historyCapacity)
    self.limiterCeiling = pow(10, configuration.limiterCeilingDB / 20)
    self.limiterRelease = 1 - exp(-1 / (rate * 0.05))
  }

  /// Processes frameCount interleaved frames in place. samples must hold
  /// frameCount * channels floats.
  public func process(interleaved samples: UnsafeMutablePointer<Float>, frameCount: Int) {
    guard configuration.isEnabled, frameCount > 0 else { return }
    let channelCount = channels
    var corrected = [Double](repeating: 0, count: channelCount)
    for frame in 0..<frameCount {
      if blockFrames >= blockSize {
        finishAnalysisBlock()
      }
      let base = frame * channelCount
      var mono = 0.0
      for channel in 0..<channelCount {
        mono += Double(samples[base + channel])
      }
      mono /= Double(channelCount)

      monoPower += mono * mono
      monoHistory[monoHistoryIndex] = Float(mono)
      monoHistoryIndex = (monoHistoryIndex + 1) % monoHistory.count
      monoHistoryFilled = min(monoHistoryFilled + 1, monoHistory.count)

      decimateSum += mono
      decimateCount += 1
      if decimateCount >= decimateFactor {
        history[historyIndex] = decimateSum / Double(decimateFactor)
        historyIndex = (historyIndex + 1) % historyCapacity
        historyFilled = min(historyFilled + 1, historyCapacity)
        decimateSum = 0
        decimateCount = 0
      }

      var peak = 0.0
      for channel in 0..<channelCount {
        let x = Double(samples[base + channel])
        var y = midCut[channel].process(x)
        y = airBoost[channel].process(y)
        corrected[channel] = y
        peak = max(peak, abs(y))
      }

      // Stereo-linked safety limiter: instant attack, slow release.
      let desired = peak > limiterCeiling ? limiterCeiling / peak : 1.0
      if desired < limiterGain {
        limiterGain = desired
      } else {
        limiterGain += limiterRelease * (1 - limiterGain)
      }
      for channel in 0..<channelCount {
        samples[base + channel] = Float(corrected[channel] * limiterGain)
      }
      blockFrames += 1
    }
  }

  /// Convenience wrapper for arrays; returns the same count, corrected in place.
  public func process(_ samples: inout [Float], frameCount: Int) {
    guard !samples.isEmpty else { return }
    let frames = min(frameCount, samples.count / channels)
    guard frames > 0 else { return }
    samples.withUnsafeMutableBufferPointer { buffer in
      guard let base = buffer.baseAddress else { return }
      process(interleaved: base, frameCount: frames)
    }
  }

  private func finishAnalysisBlock() {
    guard blockFrames > 0 else {
      updateFilters()
      return
    }
    let count = Double(blockFrames)
    let rms = sqrt(monoPower / count)
    let rmsDB = 20 * log10(max(rms, 1e-12))
    let bands = bandMeans()
    let midRelDB =
      10 * log10(max(bands.mid, 1e-20) / max(bands.body, 1e-20))
    let cliffDB =
      10 * log10(max(bands.shoulder, 1e-20) / max(bands.air, 1e-20))
    let harmonicity = measureHarmonicity()

    let audible = rmsDB >= minimumAudibleDB
    let voiced = audible && harmonicity >= voicedHarmonicity
    report.blocks += 1
    report.lastMidRelDB = midRelDB
    report.lastCliffDB = cliffDB
    report.lastHarmonicity = harmonicity
    if voiced { report.voicedBlocks += 1 }
    let blockSeconds = Double(blockSize) / sampleRate
    let engage = 1 - exp(-blockSeconds / 0.003)
    let release = 1 - exp(-blockSeconds / 0.08)

    let midThreshold = max(baselineMidRelDB + midMarginDB, minimumMidRelDB)
    let cliffThreshold = max(baselineCliffDB + cliffMarginDB, minimumCliffDB)
    let midExcess = max(0, midRelDB - midThreshold)
    let cliffExcess = max(0, cliffDB - cliffThreshold)
    // Robotic artifacts also appear as short unvoiced bursts in gaps between syllables:
    // a low-level metallic midrange peak with almost no harmonic body. They were missed by the
    // voiced-only detector, so an extreme mid excess with low harmonicity is corrected too.
    let unvoicedBurst =
      audible && harmonicity < 0.6 && midExcess >= 12.0
    let voicedRobot =
      voiced
      && midExcess >= 2.0
      && (cliffExcess >= 2.0
        || (midExcess >= extremeMidExcessDB && harmonicity >= extremeHarmonicity))
    let robotic = voicedRobot || unvoicedBurst
    // A voiced frame whose 6-9 kHz cliff is far above the recording's own drop has lost air even
    // when its midrange is not boosted; restore it without cutting the midrange.
    let airHole = voiced && !robotic && cliffExcess >= 8.0

    var targetMid = 0.0
    var targetAir = 0.0
    if robotic || airHole {
      if robotic {
        report.roboticBlocks += 1
        report.maxMidExcessDB = max(report.maxMidExcessDB, midExcess)
        report.maxCliffExcessDB = max(report.maxCliffExcessDB, cliffExcess)
      }
      if robotic {
        let aboveBaseline = max(0, midRelDB - (baselineMidRelDB + 3))
        let reduction = min(configuration.maxMidReductionDB, aboveBaseline * midRatio)
        targetMid = -reduction
      }
      if cliffExcess > 0 {
        targetAir = min(configuration.maxAirRestoreDB, cliffExcess)
      }
      holdBlocks = 5
      heldMidDB = targetMid
      heldAirDB = targetAir
    } else if holdBlocks > 0 {
      holdBlocks -= 1
      targetMid = heldMidDB
      // Air restoration belongs to voiced speech; never carry it into a short unvoiced gap.
      targetAir = voiced ? heldAirDB : 0
    }
    let midCoeff = targetMid < smoothedMidDB ? engage : release
    let airRelease = voiced ? release : max(release, 0.5)
    let airCoeff = targetAir > smoothedAirDB ? engage : airRelease
    smoothedMidDB += midCoeff * (targetMid - smoothedMidDB)
    smoothedAirDB += airCoeff * (targetAir - smoothedAirDB)
    if voiced && !robotic && !airHole {
      baselineMidRelDB += baselineAlpha * (midRelDB - baselineMidRelDB)
      baselineCliffDB += baselineAlpha * (cliffDB - baselineCliffDB)
    }
    report.lastMidGainDB = smoothedMidDB
    report.lastAirGainDB = smoothedAirDB
    report.minMidGainDB = min(report.minMidGainDB, smoothedMidDB)
    report.maxAirGainDB = max(report.maxAirGainDB, smoothedAirDB)
    updateFilters()
    blockFrames = 0
    monoPower = 0
  }

  /// Mean power per FFT bin in the body (300-1200 Hz), harsh mid (2-5 kHz), shoulder
  /// (3.5-5.5 kHz) and air (6-9 kHz) bands of the most recent window.
  private func bandMeans() -> (body: Double, mid: Double, shoulder: Double, air: Double) {
    let available = min(monoHistoryFilled, fftSize)
    guard available >= fftSize, let fft else { return (0, 0, 0, 0) }
    let start = (monoHistoryIndex - fftSize + monoHistory.count) % monoHistory.count
    for index in 0..<fftSize {
      fftInput[index] = monoHistory[(start + index) % monoHistory.count] * hannWindow[index]
    }
    var body = 0.0
    var mid = 0.0
    var shoulder = 0.0
    var air = 0.0
    var bodyBins = 0
    var midBins = 0
    var shoulderBins = 0
    var airBins = 0
    fftReal.withUnsafeMutableBufferPointer { realPart in
      fftImag.withUnsafeMutableBufferPointer { imagPart in
        var split = DSPSplitComplex(
          realp: realPart.baseAddress!, imagp: imagPart.baseAddress!)
        fftInput.withUnsafeBytes {
          vDSP_ctoz(
            $0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1,
            vDSP_Length(halfFFT))
        }
        fft.forward(input: split, output: &split)
        for bin in 1..<halfFFT {
          let hertz = Double(bin) * sampleRate / Double(fftSize)
          let power = Double(realPart[bin] * realPart[bin] + imagPart[bin] * imagPart[bin])
          if hertz >= 300, hertz <= 1_200 {
            body += power
            bodyBins += 1
          }
          if hertz >= 2_000, hertz <= 5_000 {
            mid += power
            midBins += 1
          }
          if hertz >= 3_500, hertz <= 5_500 {
            shoulder += power
            shoulderBins += 1
          }
          if hertz >= 6_000, hertz <= 9_000 {
            air += power
            airBins += 1
          }
        }
      }
    }
    return (
      bodyBins > 0 ? body / Double(bodyBins) : 0,
      midBins > 0 ? mid / Double(midBins) : 0,
      shoulderBins > 0 ? shoulder / Double(shoulderBins) : 0,
      airBins > 0 ? air / Double(airBins) : 0
    )
  }

  private func updateFilters() {
    let rate = sampleRate
    // Narrow enough to cut the harsh 2-5 kHz band without muffling 6-9 kHz; the air boost
    // restores presence only where the source has air (user, 2026-12-25).
    let midCutCoefficient = Biquad.peaking(
      center: 3_500, q: 1.2, gainDB: smoothedMidDB, sampleRate: rate)
    let airBoostCoefficient = Biquad.peaking(
      center: 7_500, q: 0.9, gainDB: smoothedAirDB, sampleRate: rate)
    for channel in 0..<channels {
      midCut[channel].update(midCutCoefficient)
      airBoost[channel].update(airBoostCoefficient)
    }
  }

  private func measureHarmonicity() -> Double {
    let available = min(historyFilled, historyCapacity)
    let decimatedRate = sampleRate / Double(decimateFactor)
    let lowLag = max(1, Int(decimatedRate / 420))
    let highLag = min(available - 1, Int(decimatedRate / 70))
    guard available >= 64, highLag > lowLag else { return 0 }
    let window = min(available, 384)
    var samples = [Double](repeating: 0, count: window)
    let start = (historyIndex - window + historyCapacity) % historyCapacity
    for index in 0..<window {
      samples[index] = history[(start + index) % historyCapacity]
    }
    var zero = 0.0
    for value in samples { zero += value * value }
    guard zero > 1e-12 else { return 0 }
    var best = 0.0
    for lag in lowLag...highLag {
      var sum = 0.0
      for index in 0..<(window - lag) {
        sum += samples[index] * samples[index + lag]
      }
      best = max(best, sum / zero)
    }
    return best
  }
}

/// Installs an AudioCorrectionProcessor as an MTAudioProcessingTap on an AVPlayerItem's audio
/// tracks, so playback is corrected in real time. Disabled clears the tap.
public enum AudioCorrectionTap {
  private final class Storage {
    var configuration: AudioCorrectionConfiguration
    var processor: AudioCorrectionProcessor?
    var interleaved = false
    var canProcess = false
    var scratch: [Float] = []

    init(configuration: AudioCorrectionConfiguration) {
      self.configuration = configuration
    }
  }

  public static func make(configuration: AudioCorrectionConfiguration) -> MTAudioProcessingTap? {
    let storage = Storage(configuration: configuration)
    var callbacks = MTAudioProcessingTapCallbacks(
      version: kMTAudioProcessingTapCallbacksVersion_0,
      clientInfo: Unmanaged.passRetained(storage).toOpaque(),
      init: { _, clientInfo, tapStorageOut in
        tapStorageOut.pointee = clientInfo
      },
      finalize: { tap in
        let storage = Unmanaged<Storage>.fromOpaque(MTAudioProcessingTapGetStorage(tap))
        storage.release()
      },
      prepare: { tap, _, processingFormat in
        let storage = Unmanaged<Storage>.fromOpaque(MTAudioProcessingTapGetStorage(tap))
          .takeUnretainedValue()
        let format = processingFormat.pointee
        let channels = max(1, Int(format.mChannelsPerFrame))
        let rate = format.mSampleRate > 0 ? format.mSampleRate : 48_000
        let isFloat =
          (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
          && format.mBitsPerChannel == 32
        storage.canProcess = isFloat && format.mFormatID == kAudioFormatLinearPCM
        storage.interleaved = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
        storage.processor =
          storage.canProcess
          ? AudioCorrectionProcessor(
            sampleRate: rate, channels: channels, configuration: storage.configuration)
          : nil
      },
      unprepare: { tap in
        let storage = Unmanaged<Storage>.fromOpaque(MTAudioProcessingTapGetStorage(tap))
          .takeUnretainedValue()
        storage.processor = nil
      },
      process: { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
        var range = CMTimeRange()
        let status = MTAudioProcessingTapGetSourceAudio(
          tap, numberFrames, bufferListInOut, flagsOut, &range, numberFramesOut)
        guard status == noErr, numberFramesOut.pointee > 0 else { return }
        let storage = Unmanaged<Storage>.fromOpaque(MTAudioProcessingTapGetStorage(tap))
          .takeUnretainedValue()
        guard let processor = storage.processor else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(bufferListInOut)
        let frames = Int(numberFramesOut.pointee)
        let channels = max(1, buffers.count)
        if storage.interleaved {
          guard let first = buffers.first?.mData else { return }
          let pointer = first.assumingMemoryBound(to: Float.self)
          processor.process(interleaved: pointer, frameCount: frames)
        } else {
          guard buffers.count >= channels else { return }
          let needed = frames * channels
          if storage.scratch.count < needed {
            storage.scratch = [Float](repeating: 0, count: needed)
          }
          storage.scratch.withUnsafeMutableBufferPointer { scratch in
            guard let scratchBase = scratch.baseAddress else { return }
            for channel in 0..<channels {
              guard let source = buffers[channel].mData?.assumingMemoryBound(to: Float.self)
              else { return }
              for frame in 0..<frames {
                scratchBase[frame * channels + channel] = source[frame]
              }
            }
            processor.process(interleaved: scratchBase, frameCount: frames)
            for channel in 0..<channels {
              guard let target = buffers[channel].mData?.assumingMemoryBound(to: Float.self)
              else { return }
              for frame in 0..<frames {
                target[frame] = scratchBase[frame * channels + channel]
              }
            }
          }
        }
      }
    )
    var tap: MTAudioProcessingTap?
    let status = MTAudioProcessingTapCreate(
      kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
    guard status == noErr, let created = tap else {
      // The retained client info would leak if the tap could not be created.
      if let clientInfo = callbacks.clientInfo {
        Unmanaged<Storage>.fromOpaque(clientInfo).release()
      }
      return nil
    }
    return created
  }

  /// Applies or removes the correction on item. Safe to call while the item is loading.
  @MainActor public static func apply(
    to item: AVPlayerItem, configuration: AudioCorrectionConfiguration
  ) async {
    guard configuration.isEnabled else {
      item.audioMix = nil
      return
    }
    let tracks: [AVAssetTrack]
    do {
      tracks = try await item.asset.loadTracks(withMediaType: .audio)
    } catch {
      return
    }
    guard !tracks.isEmpty else { return }
    let mix = AVMutableAudioMix()
    mix.inputParameters = tracks.compactMap { track in
      guard let tap = make(configuration: configuration) else { return nil }
      let parameters = AVMutableAudioMixInputParameters(track: track)
      parameters.audioTapProcessor = tap
      return parameters
    }
    item.audioMix = mix
  }
}
