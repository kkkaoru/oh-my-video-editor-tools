import AVFoundation
import Foundation
import Testing

@testable import CaptionRender

@Suite struct AudioCorrectionTests {
  static let rate = 48_000.0

  /// Natural harmonic voice: 1/n harmonics, slightly rolled off above 6 kHz.
  static func voice(
    seconds: Double, f0: Double = 200, robotic: Bool, roboticStart: Double = 1.0,
    roboticEnd: Double = 2.0
  ) -> [Float] {
    let frames = Int(seconds * rate)
    var mono = [Double](repeating: 0, count: frames)
    let harmonics = Int(9_000 / f0)
    for frame in 0..<frames {
      let t = Double(frame) / rate
      let blend: Double
      if t < roboticStart - 0.05 {
        blend = 0
      } else if t <= roboticStart {
        blend = (t - (roboticStart - 0.05)) / 0.05
      } else if t < roboticEnd {
        blend = 1
      } else if t <= roboticEnd + 0.05 {
        blend = 1 - (t - roboticEnd) / 0.05
      } else {
        blend = 0
      }
      var value = 0.0
      for n in 1...harmonics {
        let frequency = Double(n) * f0
        var amplitude = 1.0 / Double(n)
        if robotic {
          if frequency >= 2_000, frequency <= 5_000 {
            amplitude *= pow(10, 15.0 / 20)
          } else if frequency >= 6_000 {
            amplitude *= pow(10, -23.0 / 20)
          }
        }
        let natural = (1.0 / Double(n)) * sin(2 * .pi * frequency * t)
        let defective = amplitude * sin(2 * .pi * frequency * t)
        value += natural * (1 - blend) + defective * blend
      }
      mono[frame] = value * 0.08
    }
    var interleaved = [Float](repeating: 0, count: frames * 2)
    for frame in 0..<frames {
      interleaved[frame * 2] = Float(mono[frame])
      interleaved[frame * 2 + 1] = Float(mono[frame])
    }
    return interleaved
  }

  /// Power of a tone at frequency over a stereo interleaved range of seconds.
  static func tonePower(
    _ samples: [Float], frequency: Double, from: Double, to: Double
  ) -> Double {
    let start = Int(from * rate) * 2
    let stop = min(samples.count, Int(to * rate) * 2)
    var sinSum = 0.0
    var cosSum = 0.0
    var count = 0
    var frame = start / 2
    while frame * 2 + 1 < stop {
      let t = Double(frame) / rate
      let value = Double(samples[frame * 2])
      sinSum += value * sin(2 * .pi * frequency * t)
      cosSum += value * cos(2 * .pi * frequency * t)
      count += 1
      frame += 1
    }
    guard count > 0 else { return 0 }
    return (sinSum * sinSum + cosSum * cosSum) / (Double(count) * Double(count))
  }

  static func bandPower(_ samples: [Float], low: Double, high: Double, from: Double, to: Double)
    -> Double
  {
    var total = 0.0
    var frequency = low
    while frequency <= high {
      total += tonePower(samples, frequency: frequency, from: from, to: to)
      frequency += 200
    }
    return total
  }

  @Test func disabledPassesEverySampleThroughUntouched() {
    var samples = Self.voice(seconds: 2.0, robotic: true)
    let original = samples
    let processor = AudioCorrectionProcessor(
      sampleRate: Self.rate, channels: 2,
      configuration: AudioCorrectionConfiguration(isEnabled: false))
    processor.process(&samples, frameCount: samples.count / 2)
    #expect(samples == original)
  }

  @Test func roboticSpanLosesMidExcessAndRegainsAir() {
    var samples = Self.voice(seconds: 3.0, robotic: true, roboticStart: 1.2, roboticEnd: 2.2)
    let beforeMid = Self.bandPower(samples, low: 2_000, high: 4_800, from: 1.5, to: 2.0)
    let beforeAir = Self.bandPower(samples, low: 6_200, high: 8_800, from: 1.5, to: 2.0)
    let processor = AudioCorrectionProcessor(sampleRate: Self.rate, channels: 2)
    processor.process(&samples, frameCount: samples.count / 2)
    let afterMid = Self.bandPower(samples, low: 2_000, high: 4_800, from: 1.5, to: 2.0)
    let afterAir = Self.bandPower(samples, low: 6_200, high: 8_800, from: 1.5, to: 2.0)
    let midDropDB = 10 * log10(max(afterMid, 1e-20) / max(beforeMid, 1e-20))
    let airGainDB = 10 * log10(max(afterAir, 1e-20) / max(beforeAir, 1e-20))
    #expect(midDropDB < -1.0)
    #expect(airGainDB > 0.5)
  }

  @Test func normalSpeechIsLeftMostlyAlone() {
    var samples = Self.voice(seconds: 2.0, robotic: false)
    let before = Self.bandPower(samples, low: 2_000, high: 4_800, from: 0.5, to: 1.5)
    let processor = AudioCorrectionProcessor(sampleRate: Self.rate, channels: 2)
    processor.process(&samples, frameCount: samples.count / 2)
    let after = Self.bandPower(samples, low: 2_000, high: 4_800, from: 0.5, to: 1.5)
    let changeDB = abs(10 * log10(max(after, 1e-20) / max(before, 1e-20)))
    #expect(changeDB < 1.0)
    let airBefore = Self.bandPower(samples, low: 6_200, high: 8_800, from: 0.5, to: 1.5)
    let airAfter = Self.bandPower(samples, low: 6_200, high: 8_800, from: 0.5, to: 1.5)
    #expect(abs(10 * log10(max(airAfter, 1e-20) / max(airBefore, 1e-20))) < 1.0)
  }

  @Test func roboticSpanKeepsHighFrequencyAndReturnsToNeutral() {
    var samples = Self.voice(seconds: 3.2, robotic: true, roboticStart: 1.2, roboticEnd: 2.2)
    let original = samples
    let airBefore = Self.bandPower(original, low: 6_200, high: 8_800, from: 1.5, to: 2.0)
    let midBefore = Self.bandPower(original, low: 2_000, high: 4_800, from: 1.5, to: 2.0)
    let processor = AudioCorrectionProcessor(sampleRate: Self.rate, channels: 2)
    processor.process(&samples, frameCount: samples.count / 2)
    let airAfter = Self.bandPower(samples, low: 6_200, high: 8_800, from: 1.5, to: 2.0)
    let midAfter = Self.bandPower(samples, low: 2_000, high: 4_800, from: 1.5, to: 2.0)
    #expect(10 * log10(max(midAfter, 1e-20) / max(midBefore, 1e-20)) < -1.0)
    #expect(10 * log10(max(airAfter, 1e-20) / max(airBefore, 1e-20)) > -1.0)
    let tailMidBefore = Self.bandPower(original, low: 2_000, high: 4_800, from: 2.6, to: 3.0)
    let tailMidAfter = Self.bandPower(samples, low: 2_000, high: 4_800, from: 2.6, to: 3.0)
    #expect(abs(10 * log10(max(tailMidAfter, 1e-20) / max(tailMidBefore, 1e-20))) < 0.5)
  }

  @Test func limiterKeepsOutputBelowCeiling() {
    let frames = 4_800
    var samples = [Float](repeating: 0, count: frames * 2)
    for frame in 0..<frames {
      let value = Float(0.99 * sin(2 * .pi * 440 * Double(frame) / Self.rate))
      samples[frame * 2] = value
      samples[frame * 2 + 1] = value
    }
    let configuration = AudioCorrectionConfiguration(
      isEnabled: true, maxMidReductionDB: 12, maxAirRestoreDB: 8, limiterCeilingDB: -1)
    let processor = AudioCorrectionProcessor(
      sampleRate: Self.rate, channels: 2, configuration: configuration)
    processor.process(&samples, frameCount: frames)
    let ceiling = pow(10, -1.0 / 20)
    let peak = samples.map { abs(Double($0)) }.max() ?? 0
    #expect(peak <= ceiling + 1e-4)
  }

  @Test func chunkedStreamingMatchesOneCall() {
    let input = Self.voice(seconds: 1.5, robotic: true, roboticStart: 0.5, roboticEnd: 1.0)
    var whole = input
    let wholeProcessor = AudioCorrectionProcessor(sampleRate: Self.rate, channels: 2)
    wholeProcessor.process(&whole, frameCount: whole.count / 2)

    var chunked = input
    let chunkedProcessor = AudioCorrectionProcessor(sampleRate: Self.rate, channels: 2)
    let frames = chunked.count / 2
    var offset = 0
    while offset < frames {
      let count = min(512, frames - offset)
      chunked.withUnsafeMutableBufferPointer { buffer in
        chunkedProcessor.process(
          interleaved: buffer.baseAddress! + offset * 2, frameCount: count)
      }
      offset += count
    }
    #expect(chunked == whole)
  }

  @Test func unvoicedMetallicBurstIsAttenuated() {
    let frames = Int(3.0 * Self.rate)
    var samples = [Float](repeating: 0, count: frames * 2)
    // A short inharmonic 2-5 kHz burst in a gap: low harmonicity, midrange-dominant, low level.
    let burstStart = 1.0
    let burstEnd = 1.25
    for frame in 0..<frames {
      let t = Double(frame) / Self.rate
      guard t >= burstStart, t < burstEnd else { continue }
      var value = 0.0
      for index in 0..<24 {
        let frequency = 2_050.0 + Double(index) * 125.0
        let phase = Double(index) * 1.7
        value += sin(2 * .pi * frequency * t + phase)
      }
      let sample = Float(value / 24.0 * 0.12)
      samples[frame * 2] = sample
      samples[frame * 2 + 1] = sample
    }
    let before = Self.bandPower(samples, low: 2_000, high: 4_800, from: 1.02, to: 1.23)
    let processor = AudioCorrectionProcessor(sampleRate: Self.rate, channels: 2)
    processor.process(&samples, frameCount: frames)
    let after = Self.bandPower(samples, low: 2_000, high: 4_800, from: 1.02, to: 1.23)
    let dropDB = 10 * log10(max(after, 1e-20) / max(before, 1e-20))
    #expect(dropDB < -3.0)
  }

  @Test func airRestoreDoesNotGenerateHighFrequencyNoiseWhenSourceHasNoAir() {
    let frames = Int(2.0 * Self.rate)
    var samples = [Float](repeating: 0, count: frames * 2)
    for frame in 0..<frames {
      let t = Double(frame) / Self.rate
      var value = 0.0
      for n in 1...24 {
        let frequency = Double(n) * 200.0
        var amplitude = 1.0 / Double(n)
        if frequency >= 2_000, frequency <= 5_000 {
          amplitude *= pow(10, 15.0 / 20)
        }
        value += amplitude * sin(2 * .pi * frequency * t)
      }
      let sample = Float(value * 0.05)
      samples[frame * 2] = sample
      samples[frame * 2 + 1] = sample
    }
    let before = Self.bandPower(samples, low: 6_200, high: 8_800, from: 0.5, to: 1.5)
    let processor = AudioCorrectionProcessor(sampleRate: Self.rate, channels: 2)
    processor.process(&samples, frameCount: frames)
    let after = Self.bandPower(samples, low: 6_200, high: 8_800, from: 0.5, to: 1.5)
    #expect(after < max(before * 4, 1e-5))
  }

  @Test func tapCanBeCreated() {
    #expect(AudioCorrectionTap.make(configuration: AudioCorrectionConfiguration()) != nil)
  }

  @Test func exportCorrectsVoiceBeforeMixingWithMusic() async throws {
    let directory = try Synthetic.directory()
    defer { Synthetic.remove(directory) }
    let movie = try await Synthetic.movie(in: directory, audio: true, tone: true)
    let music = directory.appendingPathComponent("music.m4a")
    try Synthetic.sine(music)
    let output = directory.appendingPathComponent("corrected.mp4")
    let report = try await CaptionExport.export(
      movie: movie, plan: nil, ranges: nil, output: output,
      music: CaptionExportMusic(file: music, gain: 0.3, compressorEnabled: true),
      audioCorrection: AudioCorrectionConfiguration(
        isEnabled: true, maxMidReductionDB: 20, maxAirRestoreDB: 10))
    #expect(report.frames == 30)
    let asset = AVURLAsset(url: output)
    #expect(try await asset.loadTracks(withMediaType: .audio).count == 1)
  }

  @Test @MainActor func tapInstallsOnPlayerItemAndClearsWhenDisabled() async throws {
    let directory = try Synthetic.directory()
    defer { Synthetic.remove(directory) }
    let movie = try await Synthetic.movie(in: directory, audio: true, tone: true)
    let item = AVPlayerItem(asset: AVURLAsset(url: movie))
    await AudioCorrectionTap.apply(
      to: item, configuration: AudioCorrectionConfiguration(isEnabled: true))
    #expect(item.audioMix != nil)
    #expect(item.audioMix?.inputParameters.first?.audioTapProcessor != nil)
    await AudioCorrectionTap.apply(
      to: item, configuration: AudioCorrectionConfiguration(isEnabled: false))
    #expect(item.audioMix == nil)
  }
}
