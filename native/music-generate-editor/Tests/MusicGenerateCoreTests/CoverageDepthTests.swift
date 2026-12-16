import AVFoundation
import AppKit
import Foundation
import Testing

@testable import MusicGenerateCore

private func scratch(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(
        path: "mge-depth-\(label)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func tone(
    _ seconds: Double, frequency: Double = 440, amplitude: Float = 0.5,
    sampleRate: Double = 48_000, channels: AVAudioChannelCount = 2
) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels)!
    let frames = AVAudioFrameCount(seconds * sampleRate)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    for channel in 0..<Int(channels) {
        let samples = buffer.floatChannelData![channel]
        for frame in 0..<Int(frames) {
            samples[frame] =
                amplitude * Float(sin(2 * .pi * frequency * Double(frame) / sampleRate))
        }
    }
    return buffer
}

private func writeRaw(_ buffer: AVAudioPCMBuffer, to url: URL) throws {
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: buffer.format.sampleRate,
        AVNumberOfChannelsKey: buffer.format.channelCount,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
    ]
    let file = try AVAudioFile(forWriting: url, settings: settings)
    try file.write(from: buffer)
}

private func firstSample(_ buffer: AVAudioPCMBuffer) -> Float {
    buffer.floatChannelData?[0][0] ?? 0
}

private func rms(_ buffer: AVAudioPCMBuffer) -> Float {
    guard let data = buffer.floatChannelData else { return 0 }
    return AcceleratedDSP.rms(data[0], count: Int(buffer.frameLength))
}

// MARK: - Mixdown

@Suite("Mixdown depth")
struct MixdownDepthTests {
    @Test func emptyArrangementAndMutedLanesThrowEmpty() throws {
        #expect(throws: Mixdown.Failure.self) {
            _ = try Mixdown.render(Arrangement()) { URL(fileURLWithPath: $0) }
        }
        let muted = Arrangement(lanes: [
            Lane(name: "Muted", clips: [Clip(file: "x.wav", length: 1)], muted: true)
        ])
        #expect(throws: Mixdown.Failure.self) {
            _ = try Mixdown.render(muted) { URL(fileURLWithPath: $0) }
        }
        #expect(Mixdown.Failure.empty.description == "the arrangement has no clips")
        #expect(Mixdown.Failure.unreadable("/x.wav").description == "cannot read /x.wav")
    }

    @Test func unreadableClipIsReported() throws {
        let arrangement = Arrangement(lanes: [
            Lane(name: "L", clips: [Clip(file: "missing.wav", length: 1)])
        ])
        #expect(throws: Mixdown.Failure.self) {
            _ = try Mixdown.render(arrangement) { URL(fileURLWithPath: $0) }
        }
    }

    @Test func renderAppliesGainFadesPanReverseAndLimiter() throws {
        let directory = try scratch("mix")
        let source = directory.appending(path: "tone.wav")
        try AudioAssembly.write(tone(1.0, amplitude: 0.4), to: source)
        let arrangement = Arrangement(
            lanes: [
                Lane(
                    name: "L",
                    clips: [
                        Clip(
                            file: "tone.wav", start: 0, length: 0.5, gain: 1, pan: -0.5,
                            fadeIn: 0.05, fadeOut: 0.05, reversed: true)
                    ],
                    volume: 0.8, pan: 0.2),
                Lane(
                    name: "M", clips: [Clip(file: "tone.wav", start: 0, length: 0.5, gain: 2)],
                    solo: false),
            ],
            masterGain: 1.5, limiter: true)
        let mix = try Mixdown.render(arrangement) { directory.appending(path: $0) }
        #expect(mix.frameLength > 0)
        let peak = AcceleratedDSP.peak(mix.floatChannelData![0], count: Int(mix.frameLength))
        #expect(peak <= 1.0)
        #expect(peak > 0.5)

        // Solo silences the other lane; the master fader scales the sum.
        let soloed = Arrangement(
            lanes: [
                Lane(name: "A", clips: [Clip(file: "tone.wav", length: 0.25)]),
                Lane(name: "B", clips: [Clip(file: "tone.wav", length: 0.25)], solo: true),
            ], masterGain: 0.5, limiter: false)
        let soloMix = try Mixdown.render(soloed) { directory.appending(path: $0) }
        #expect(rms(soloMix) > 0)
        let limited = try Mixdown.render(
            Arrangement(
                lanes: [Lane(name: "A", clips: [Clip(file: "tone.wav", length: 0.25)])],
                masterGain: 1, limiter: true)
        ) { directory.appending(path: $0) }
        #expect(abs(rms(soloMix) - rms(limited) * 0.5) < 0.05)
    }

    @Test func renderLaneHandlesMonoAndShortClips() throws {
        let directory = try scratch("mono")
        let mono = directory.appending(path: "mono.wav")
        try writeRaw(tone(0.5, sampleRate: 44_100, channels: 1), to: mono)
        let lane = Lane(name: "Mono", clips: [Clip(file: "mono.wav", start: 0.1, length: 0.2)])
        let rendered = try #require(
            try Mixdown.renderLane(lane, duration: 0.4) { directory.appending(path: $0) })
        #expect(abs(AudioAssembly.seconds(rendered) - 0.4) < 0.02)

        // A clip past the end of the lane is skipped.
        let late = Lane(name: "Late", clips: [Clip(file: "mono.wav", start: 5, length: 0.2)])
        #expect(try Mixdown.renderLane(late, duration: 0.4) { directory.appending(path: $0) } == nil)
        // A muted clip writes nothing.
        let muted = Lane(name: "Muted", clips: [Clip(file: "mono.wav", muted: true)])
        #expect(try Mixdown.renderLane(muted, duration: 0.4) { directory.appending(path: $0) } == nil)
    }

    @Test func crossfadedSkipsMutedAndUnknownLengths() {
        let clips = [
            Clip(file: "a", start: 0, length: nil),
            Clip(file: "b", start: 0.5, length: 1),
            Clip(file: "c", start: 1.0, length: 1, fadeIn: 0.1, fadeOut: 0.2),
            Clip(file: "d", start: 1.5, length: 1, muted: true),
            Clip(file: "e", start: 2.0, length: 1),
        ]
        let shaped = Mixdown.crossfaded(clips)
        #expect(shaped.map(\.clip.file) == ["a", "b", "c", "e"])
        #expect(shaped[1].fadeOut == 0.5)
        #expect(shaped[2].fadeIn == 0.1)
        #expect(shaped[2].fadeOut == 0.2)
    }

    @Test func everyEffectStageRuns() {
        // Drive
        let driven = tone(0.2, amplitude: 0.5)
        Mixdown.apply(effects: ChannelEffects(drive: 3), to: driven)
        #expect(rms(driven) > 0)

        // Three-band shelves (positive and negative gains)
        for gains in [(6.0, -3.0, 4.0), (-4.0, 2.0, -6.0)] {
            let shelved = tone(0.2)
            Mixdown.apply(
                effects: ChannelEffects(lowGain: gains.0, midGain: gains.1, highGain: gains.2),
                to: shelved)
            #expect(rms(shelved) > 0)
        }

        // Compressor with makeup, positive and negative samples
        let squashed = tone(0.2, amplitude: 0.9)
        Mixdown.apply(effects: ChannelEffects(threshold: -24, ratio: 6), to: squashed)
        #expect(rms(squashed) > 0)

        // Low cut with resonance
        let lowCut = tone(0.2)
        Mixdown.apply(effects: ChannelEffects(lowCutHz: 500, resonance: 0.8), to: lowCut)
        #expect(rms(lowCut) > 0)

        // High cut with resonance
        let highCut = tone(0.2)
        Mixdown.apply(effects: ChannelEffects(highCutHz: 1000, resonance: 0.5), to: highCut)
        #expect(rms(highCut) > 0)

        // Chorus
        let chorus = tone(0.3)
        Mixdown.apply(effects: ChannelEffects(chorus: 0.6), to: chorus)
        #expect(rms(chorus) > 0)

        // Delay
        let delay = tone(0.3)
        Mixdown.apply(effects: ChannelEffects(delay: 0.5, delaySeconds: 0.05), to: delay)
        #expect(rms(delay) > 0)

        // Reverb
        let reverb = tone(0.3)
        Mixdown.apply(effects: ChannelEffects(reverb: 0.4), to: reverb)
        #expect(rms(reverb) > 0)

        // All stages at once on a short buffer (fade/tap guards).
        let everything = tone(0.1)
        Mixdown.apply(
            effects: ChannelEffects(
                lowCutHz: 80, highCutHz: 8000, reverb: 0.3, delay: 0.2, delaySeconds: 0.01,
                drive: 2, lowGain: 1, midGain: 1, highGain: 1, threshold: -10, ratio: 2,
                resonance: 0.3, chorus: 0.3, bitcrush: 8),
            to: everything)
        #expect(rms(everything) > 0)
    }
}

// MARK: - AcceleratedDSP & MetalMix

@Suite("Accelerated DSP depth")
struct AcceleratedDSPDepthTests {
    @Test func vectorOpsHandleZeroAndNormalCounts() {
        var target = [Float](repeating: 1, count: 4)
        var source = [Float](repeating: 2, count: 4)
        target.withUnsafeMutableBufferPointer { t in
            source.withUnsafeBufferPointer { s in
                AcceleratedDSP.blend(
                    target: t.baseAddress!, source: s.baseAddress!, count: 0,
                    targetGain: 2, sourceGain: 3)
                AcceleratedDSP.add(target: t.baseAddress!, source: s.baseAddress!, count: 0)
                AcceleratedDSP.scale(t.baseAddress!, by: 2, count: 0)
                AcceleratedDSP.copy(target: t.baseAddress!, source: s.baseAddress!, count: 0)
                AcceleratedDSP.zero(t.baseAddress!, count: 0)
                AcceleratedDSP.drive(t.baseAddress!, by: 2, count: 0)
                AcceleratedDSP.bitcrush(t.baseAddress!, steps: 4, count: 0)
                #expect(AcceleratedDSP.rms(s.baseAddress!, count: 0) == 0)
                #expect(AcceleratedDSP.peak(s.baseAddress!, count: 0) == 0)

                AcceleratedDSP.blend(
                    target: t.baseAddress!, source: s.baseAddress!, count: 4,
                    targetGain: 2, sourceGain: 3)
                #expect(t[0] == 8)
                AcceleratedDSP.add(target: t.baseAddress!, source: s.baseAddress!, count: 4)
                #expect(t[0] == 10)
                AcceleratedDSP.scale(t.baseAddress!, by: 0.5, count: 4)
                #expect(t[0] == 5)
                AcceleratedDSP.copy(target: t.baseAddress!, source: s.baseAddress!, count: 4)
                #expect(t[0] == 2)
                AcceleratedDSP.zero(t.baseAddress!, count: 4)
                #expect(t[0] == 0)
            }
        }
    }

    @Test func crossfadeBlendsAndHandlesGuards() {
        var head = [Float](repeating: 1, count: 4)
        var tail = [Float](repeating: 0, count: 4)
        var out = [Float](repeating: 9, count: 4)
        head.withUnsafeBufferPointer { h in
            tail.withUnsafeBufferPointer { t in
                out.withUnsafeMutableBufferPointer { o in
                    AcceleratedDSP.crossfade(
                        head: h.baseAddress!, tail: t.baseAddress!, out: o.baseAddress!,
                        count: 0, fade: 4)
                    AcceleratedDSP.crossfade(
                        head: h.baseAddress!, tail: t.baseAddress!, out: o.baseAddress!,
                        count: 4, fade: 0)
                    #expect(o[0] == 9)
                    AcceleratedDSP.crossfade(
                        head: h.baseAddress!, tail: t.baseAddress!, out: o.baseAddress!,
                        count: 4, fade: 4)
                    #expect(o[0] == 1)
                    #expect(abs(o[3] - 0.25) < 1e-5)
                }
            }
        }
    }

    @Test func driveAndBitcrushTransformSamples() {
        var samples: [Float] = [0.5, -0.5, 0, 1]
        samples.withUnsafeMutableBufferPointer { buffer in
            let pointer = buffer.baseAddress!
            AcceleratedDSP.drive(pointer, by: 0.5, count: 4)
            #expect(buffer[0] == 0.5)
            AcceleratedDSP.drive(pointer, by: 2, count: 4)
            #expect(buffer[0] > 0.5)
            AcceleratedDSP.bitcrush(pointer, steps: 0, count: 4)
            let before = buffer[0]
            AcceleratedDSP.bitcrush(pointer, steps: 4, count: 4)
            #expect(buffer[0] != before || buffer[0] == 0)
            #expect(AcceleratedDSP.rms(pointer, count: 4) > 0)
            #expect(AcceleratedDSP.peak(pointer, count: 4) > 0)
        }
    }

    @Test func metalBlendFallsBackForTinyCountsAndRunsLarge() {
        // Below the Metal threshold the Accelerate path is used and returns false.
        var small = [Float](repeating: 1, count: 8)
        var smallSource = [Float](repeating: 2, count: 8)
        small.withUnsafeMutableBufferPointer { t in
            smallSource.withUnsafeBufferPointer { s in
                let used = MetalMix.blend(
                    target: t.baseAddress!, source: s.baseAddress!, count: 8,
                    targetGain: 1, sourceGain: 1)
                #expect(!used)
                #expect(t[0] == 3)
            }
        }
        // Large count: either the GPU or the CPU path, both must produce the sum.
        let count = 1 << 16
        var large = [Float](repeating: 1, count: count)
        var largeSource = [Float](repeating: 2, count: count)
        large.withUnsafeMutableBufferPointer { t in
            largeSource.withUnsafeBufferPointer { s in
                _ = MetalMix.blend(
                    target: t.baseAddress!, source: s.baseAddress!, count: count,
                    targetGain: 2, sourceGain: 3)
                #expect(abs(t[0] - 8) < 1e-4)
                #expect(abs(t[count - 1] - 8) < 1e-4)
            }
        }
    }
}

// MARK: - AudioAssembly

@Suite("Audio assembly depth")
struct AudioAssemblyDepthTests {
    @Test func readConvertsSampleRateAndChannelCount() throws {
        let directory = try scratch("convert")
        let mono = directory.appending(path: "mono.wav")
        try writeRaw(tone(0.25, sampleRate: 44_100, channels: 1), to: mono)
        let converted = try AudioAssembly.read(mono)
        #expect(converted.format.sampleRate == 48_000)
        #expect(converted.format.channelCount == 2)
        #expect(abs(AudioAssembly.seconds(converted) - 0.25) < 0.05)
    }

    @Test func readRejectsMissingAndEmptyFiles() throws {
        let directory = try scratch("badread")
        #expect(throws: (any Error).self) {
            _ = try AudioAssembly.read(directory.appending(path: "nope.wav"))
        }
        #expect(AudioAssembly.Failure.unreadable("/x").description == "cannot read audio at /x")
    }

    @Test func foldReturnsBufferWhenFadeIsZeroOrTooLarge() throws {
        let short = tone(0.0001)
        let clamped = try AudioAssembly.fold(short, crossfade: 0.03)
        #expect(clamped.frameLength == 3)
        let zero = try AudioAssembly.fold(tone(0.1), crossfade: 0)
        #expect(zero.frameLength == tone(0.1).frameLength)
        let folded = try AudioAssembly.fold(tone(0.5), crossfade: 0.05)
        #expect(abs(AudioAssembly.seconds(folded) - 0.45) < 0.01)
    }

    @Test func concatHandlesEmptySingleAndCrossfade() throws {
        #expect(throws: AudioAssembly.Failure.self) {
            _ = try AudioAssembly.concat([], crossfade: 0)
        }
        let single = tone(0.1)
        let one = try AudioAssembly.concat([single], crossfade: 0.01)
        #expect(one.frameLength == single.frameLength)

        let joined = try AudioAssembly.concat([tone(0.2), tone(0.2)], crossfade: 0.05)
        #expect(abs(AudioAssembly.seconds(joined) - 0.35) < 0.01)

        // A part shorter than the crossfade exercises the overlap clamp.
        let tiny = try AudioAssembly.concat([tone(0.01), tone(0.2), tone(0.01)], crossfade: 0.05)
        #expect(tiny.frameLength > 0)
    }

    @Test func repeatPartAndFitCoverTheLength() throws {
        let part = tone(0.1)
        let unchanged = try AudioAssembly.repeatPart(part, toCover: 0.05)
        #expect(unchanged.frameLength == part.frameLength)
        let repeated = try AudioAssembly.repeatPart(part, toCover: 0.35)
        #expect(abs(AudioAssembly.seconds(repeated) - 0.4) < 0.02)

        let fitted = try AudioAssembly.fit(tone(0.1), toSeconds: 0.35, loop: true)
        #expect(abs(AudioAssembly.seconds(fitted) - 0.35) < 0.01)

        let padded = try AudioAssembly.fit(tone(0.1), toSeconds: 0.3, loop: false)
        #expect(abs(AudioAssembly.seconds(padded) - 0.3) < 0.01)
        #expect(padded.floatChannelData![0][Int(0.2 * 48_000)] == 0)

        let same = try AudioAssembly.fit(tone(0.1), toSeconds: 0.1, loop: false)
        #expect(abs(AudioAssembly.seconds(same) - 0.1) < 0.01)

        let zero = try AudioAssembly.fit(tone(0.1), toSeconds: 0, loop: false)
        #expect(zero.frameLength == tone(0.1).frameLength)
    }

    @Test func placePutsGeneratedBeforeOrAfter() throws {
        let generated = tone(0.1, frequency: 220)
        let source = tone(0.1, frequency: 440)
        #expect(
            try AudioAssembly.place(
                generated: generated, source: nil, placement: .before, crossfade: 0
            ).frameLength == generated.frameLength)
        #expect(
            try AudioAssembly.place(
                generated: generated, source: source, placement: .replace, crossfade: 0
            ).frameLength == generated.frameLength)
        let before = try AudioAssembly.place(
            generated: generated, source: source, placement: .before, crossfade: 0.02)
        let after = try AudioAssembly.place(
            generated: generated, source: source, placement: .after, crossfade: 0.02)
        #expect(abs(AudioAssembly.seconds(before) - 0.18) < 0.01)
        #expect(abs(AudioAssembly.seconds(after) - 0.18) < 0.01)
    }
}

// MARK: - AbcScore & AbcRetake

@Suite("ABC parsing depth")
struct AbcScoreDepthTests {
    @Test func parsesHeaderVariantsAndGraceNotes() throws {
        let abc = """
            X:1
            L:1/8
            Q:1/4=90
            K:D
            V: Lead name="Lead"
            !trill!{AB}C2 c'/2 | d3/4 =C1/2 |
            """
        let score = try AbcScore.decode(abc)
        #expect(score.tempoBPM == 90)
        #expect(score.tracks[0].name == "Lead")
        // D major puts sharps on F and C; C is natural via "=", grace notes are skipped.
        let pitches = score.tracks[0].notes.map(\.pitch)
        #expect(pitches.contains(61))
        #expect(pitches.contains(74))
        #expect(pitches.contains(60))
        #expect(pitches.count == 4)
    }

    @Test func parsesFlatsAndMinorKeySignatures() throws {
        let abc = """
            X:1
            L:1/4
            K:Eb
            V: A
            _E B |
            K:Cm
            V: B
            E A |
            """
        let score = try AbcScore.decode(abc)
        #expect(score.tracks.count == 2)
        let a = score.tracks[0].notes
        // Eb key signature flattens E, A and B.
        #expect(a[0].pitch == 63)
        #expect(a[1].pitch == 70)
        let b = score.tracks[1].notes
        // C minor flattens E, A and B.
        #expect(b[0].pitch == 63)
        #expect(b[1].pitch == 68)
    }

    @Test func handlesVoicesWithoutNamesAndInlineVoiceSwitches() throws {
        let abc = """
            X:1
            L:1/4
            K:C
            V:1
            C D |
            V:2
            E F |
            [V:1] G A |
            """
        let score = try AbcScore.decode(abc)
        #expect(score.tracks.count == 2)
        #expect(score.tracks.map(\.name) == ["1", "2"])
        // Notes with no voice header become the unnamed "Music" lane.
        let plain = try AbcScore.decode("X:1\nL:1/4\nK:C\nC D E |\n")
        #expect(plain.tracks.map(\.name) == ["Music"])
    }

    @Test func fractionAndDurationEdgeCases() throws {
        let abc = """
            X:1
            L:1/4
            K:C
            C/ D/ / E3 F |
            """
        let score = try AbcScore.decode(abc)
        #expect(score.tracks[0].notes.count >= 4)
    }

    @Test func malformedFieldsFallBackToDefaults() throws {
        let abc = """
            X:1
            L:bad
            Q:noequals
            K:H
            Z:extra
            M:7/8
            C D |
            """
        let score = try AbcScore.decode(abc)
        #expect(score.tempoBPM == 120)
        #expect(score.tracks[0].notes.count == 2)
    }
}

@Suite("ABC retake depth")
struct AbcRetakeDepthTests {
    @Test func cutBeforeHandlesInlineVoiceTagsAndComments() throws {
        let abc = """
            X:1
            M:4/4
            K:C
            % a comment line
            [V:A] C4 D4 | E4 F4 |
            [V:B] G4 A4 | B4 c4 |
            """
        let cut = try #require(AbcRetake.cutBefore(abc, keep: 2))
        #expect(cut.bars == 2)
        #expect(cut.prefix.contains("C4"))
        // A bar rest with "Z4" counts four bars at once.
        let rests = """
            X:1
            M:4/4
            K:C
            V:A
            C4 D4 | Z4 | E4 |
            """
        let restCut = AbcRetake.cutBefore(rests, keep: 4)
        #expect(restCut != nil)
    }

    @Test func cutBeforeStopsWhenOneVoiceRunsPast() throws {
        let abc = """
            X:1
            M:4/4
            K:C
            V:A
            C4 D4 | E4 F4 | G4 A4 |
            V:B
            C4 D4 | E4 F4 |
            """
        #expect(AbcRetake.cutBefore(abc, keep: 2) == nil)
        let cut = AbcRetake.cutBefore(abc, keep: 3)
        #expect(cut?.bars == 2)
    }
}

// MARK: - MidiFile

@Suite("MIDI depth")
struct MidiFileDepthTests {
    private func midi(_ trackBody: [UInt8], ppq: UInt16 = 96) -> Data {
        var bytes: [UInt8] = []
        bytes += Array("MThd".utf8)
        bytes += [
            0, 0, 0, 6, 0, 0, 0, 1, UInt8(ppq >> 8), UInt8(ppq & 0xFF),
        ]
        bytes += Array("MTrk".utf8)
        let length = UInt32(trackBody.count)
        bytes += [
            UInt8((length >> 24) & 0xFF), UInt8((length >> 16) & 0xFF),
            UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF),
        ]
        bytes += trackBody
        return Data(bytes)
    }

    @Test func failureDescriptions() {
        #expect(MidiFile.Failure.notMidi.description == "not a Standard MIDI File")
        #expect(MidiFile.Failure.truncated.description == "MIDI file ends inside a chunk")
        #expect(
            MidiFile.Failure.unsupported("x").description == "unsupported MIDI feature: x")
    }

    @Test func rejectsTruncatedAndUnsupportedEvents() {
        // Data byte without a status (running status never set).
        #expect(throws: MidiFile.Failure.self) {
            try MidiFile.decode(midi([0x00, 0x3C, 0x40, 0x00, 0xFF, 0x2F, 0x00]))
        }
        // SMPTE time division is not supported.
        #expect(throws: MidiFile.Failure.self) {
            try MidiFile.decode(midi([0x00, 0xFF, 0x2F, 0x00], ppq: 0))
        }
        // Truncated note event.
        #expect(throws: MidiFile.Failure.self) {
            try MidiFile.decode(midi([0x00, 0x90, 0x3C]))
        }
        // Truncated meta event.
        #expect(throws: MidiFile.Failure.self) {
            try MidiFile.decode(midi([0x00, 0xFF, 0x51, 0x03, 0x01]))
        }
        // Truncated header chunk.
        #expect(throws: MidiFile.Failure.self) {
            try MidiFile.decode(Data("MThd".utf8))
        }
        // Variable length quantity over four bytes.
        #expect(throws: MidiFile.Failure.self) {
            try MidiFile.decode(midi([0x80, 0x80, 0x80, 0x80, 0x00]))
        }
    }

    @Test func decodesEveryChannelEventAndRunningStatus() throws {
        // Note on with running status, controller, aftertouch, pitch bend, program,
        // channel pressure, sysex and a truncated-at-end track header.
        let body: [UInt8] = [
            0x00, 0x90, 0x3C, 0x64,
            0x60, 0x3C, 0x00,  // running status note off
            0x00, 0xB0, 0x07, 0x7F,
            0x00, 0xA0, 0x3C, 0x20,
            0x00, 0xE0, 0x00, 0x40,
            0x00, 0xC0, 0x05,
            0x00, 0xD0, 0x40,
            0x00, 0xF0, 0x02, 0x7E, 0x7F,
            0x00, 0xFF, 0x01, 0x01, 0x41,
            0x00, 0xFF, 0x2F, 0x00,
        ]
        let decoded = try MidiFile.decode(midi(body))
        #expect(decoded.tracks.count == 1)
        #expect(decoded.tracks[0].notes.count == 1)
        #expect(decoded.tracks[0].program == 5)
    }

    @Test func closesOpenNotesAtEndOfTrackAndNamesUnnamedTracks() throws {
        let body: [UInt8] = [
            0x00, 0x99, 0x24, 0x60,
            0x30, 0x24, 0x00,
            0x00, 0x99, 0x26, 0x50,
            0x00, 0xFF, 0x2F, 0x00,
        ]
        let decoded = try MidiFile.decode(midi(body))
        #expect(decoded.tracks[0].isDrum)
        #expect(decoded.tracks[0].name == "Drums")
        #expect(decoded.tracks[0].notes.count == 2)
        // The second note is still open at the end, so it closes on the last tick.
        #expect(decoded.tracks[0].notes[1].length >= 1)

        let melodic: [UInt8] = [
            0x00, 0x91, 0x3C, 0x60,
            0x30, 0x3C, 0x00,
            0x00, 0xFF, 0x2F, 0x00,
        ]
        let named = try MidiFile.decode(midi(melodic))
        #expect(named.tracks[0].name == "Track 2")
    }
}

// MARK: - LibraryMetadata & LibraryQuery

@Suite("Library depth")
struct LibraryMetadataDepthTests {
    private func project(
        _ title: String, favourite: Bool = false, tags: [String] = [],
        collections: [String] = [], trashed: Date? = nil, modified: Date = Date(),
        takes: [Take] = [], lanes: Int = 0, notes: Bool = false
    ) -> Project {
        var project = Project(title: title, prompt: "\(title) prompt")
        project.library = LibraryMetadata(
            favourite: favourite, tags: tags, collections: collections, trashedAt: trashed,
            plays: 0)
        project.modifiedAt = modified
        project.createdAt = modified
        project.takes = takes
        project.arrangement.lanes = (0..<lanes).map { Lane(name: "L\($0)") }
        if notes {
            project.score = Score(tracks: [Track(name: "T", notes: [Note(pitch: 60, start: 0, length: 10)])])
        }
        return project
    }

    @Test func metadataPurgeDateAndDecodeDefaults() throws {
        let metadata = LibraryMetadata()
        #expect(!metadata.isTrashed)
        #expect(metadata.purgeDate() == nil)
        let trashed = LibraryMetadata(trashedAt: Date(timeIntervalSince1970: 0))
        #expect(trashed.isTrashed)
        #expect(
            trashed.purgeDate() == Date(timeIntervalSince1970: TimeInterval(30 * 86_400)))
        #expect(LibraryMetadata.trashDays == 30)

        let decoded = try JSONDecoder().decode(LibraryMetadata.self, from: Data("{}".utf8))
        #expect(decoded == LibraryMetadata())
    }

    @Test func filterAndSortLabelsAndSymbols() {
        for filter in LibraryFilter.allCases {
            #expect(!filter.label.isEmpty)
            #expect(!filter.symbol.isEmpty)
            #expect(filter.id == filter.rawValue)
        }
        for sort in LibrarySort.allCases {
            #expect(!sort.label.isEmpty)
            #expect(sort.id == sort.rawValue)
        }
        for preset in LibraryDatePreset.allCases {
            #expect(!preset.label.isEmpty)
            #expect(preset.id == preset.rawValue)
        }
    }

    @Test func datePresetsComputeWholeDayRanges() {
        let calendar = Calendar(identifier: .gregorian)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(LibraryDatePreset.all.days(now: now, calendar: calendar) == nil)
        let today = LibraryDatePreset.today.days(now: now, calendar: calendar)
        #expect(today?.from == calendar.startOfDay(for: now))
        let week = LibraryDatePreset.week.days(now: now, calendar: calendar)
        #expect(week != nil)
        let month = LibraryDatePreset.month.days(now: now, calendar: calendar)
        #expect(month != nil)
    }

    @Test func everyFilterAndDateRangeNarrowsTheLibrary() {
        let now = Date()
        let old = Date(timeIntervalSince1970: 100)
        let songs = [
            project(
                "Fresh", favourite: true, tags: ["lofi"], collections: ["A"], modified: now,
                takes: [Take(file: "a.wav")], lanes: 2, notes: true),
            project("Plain", modified: old),
            project("Trashed", trashed: now, modified: now),
        ]
        #expect(LibraryQuery.apply(songs, filter: .all, now: now).map(\.title) == ["Fresh", "Plain"])
        #expect(
            LibraryQuery.apply(songs, filter: .favourites, now: now).map(\.title) == ["Fresh"])
        #expect(LibraryQuery.apply(songs, filter: .today, now: now).map(\.title) == ["Fresh"])
        #expect(LibraryQuery.apply(songs, filter: .made, now: now).map(\.title) == ["Fresh"])
        #expect(
            LibraryQuery.apply(songs, filter: .hasStems, now: now).map(\.title) == ["Fresh"])
        #expect(
            LibraryQuery.apply(songs, filter: .hasNotes, now: now).map(\.title) == ["Fresh"])
        #expect(
            LibraryQuery.apply(songs, filter: .trash, now: now).map(\.title) == ["Trashed"])

        #expect(
            LibraryQuery.apply(songs, collection: "A", now: now).map(\.title) == ["Fresh"])
        #expect(LibraryQuery.apply(songs, tag: "lofi", now: now).map(\.title) == ["Fresh"])
        #expect(
            LibraryQuery.apply(songs, from: now, to: now, now: now).map(\.title) == ["Fresh"])
        #expect(
            LibraryQuery.apply(songs, from: old, to: old, now: now).map(\.title) == ["Plain"])
        #expect(
            LibraryQuery.apply(songs, sort: .oldest, now: now).map(\.title) == ["Plain", "Fresh"])
        #expect(
            LibraryQuery.apply(songs, sort: .played, now: now).map(\.title) == ["Fresh", "Plain"])

        #expect(LibraryQuery.collections(in: songs) == ["A"])
        #expect(LibraryQuery.tags(in: songs) == ["lofi"])
    }

    @Test func paginationAndExpiredTrash() {
        #expect(LibraryQuery.page([1, 2, 3, 4, 5], page: 0, size: 2) == [1, 2])
        #expect(LibraryQuery.page([1, 2, 3, 4, 5], page: 9, size: 2) == [5])
        #expect(LibraryQuery.page([1, 2, 3, 4, 5], page: 0, size: 0).isEmpty)
        #expect(LibraryQuery.page([Int](), page: 0, size: 2).isEmpty)
        #expect(LibraryQuery.pageCount(5, size: 2) == 3)
        #expect(LibraryQuery.pageCount(0, size: 2) == 1)
        #expect(LibraryQuery.pageCount(5, size: 0) == 1)

        let old = project("Old", trashed: Date(timeIntervalSince1970: 0))
        let fresh = project("Fresh", trashed: Date())
        #expect(LibraryQuery.expired([old, fresh]).map(\.title) == ["Old"])
        #expect(LibraryQuery.expired([fresh]).isEmpty)
    }
}

// MARK: - LyricsMap & Lyrics

@Suite("Lyrics depth")
struct LyricsMapDepthTests {
    @Test func russianAndSilentEndingsAndShortWords() {
        #expect(LyricsMap.syllables(inWord: "привет") == ["при", "вет"])
        #expect(LyricsMap.syllables(inWord: "дом") == ["дом"])
        #expect(LyricsMap.syllables(inWord: "a") == ["a"])
        #expect(LyricsMap.syllables(inWord: "time") == ["time"])
        #expect(LyricsMap.syllables(inWord: "boxes") == ["bo", "xes"])
        #expect(LyricsMap.syllables(inWord: "walked") == ["walked"])
        #expect(LyricsMap.syllables(inLine: "Hold the line") == ["Hold", "the", "line"])
    }

    @Test func blocksSplitOnTagsAndBrackets() {
        let blocks = LyricsMap.blocks(
            "Opening line\n[Chorus]\nSing it\n(Chorus)\nAgain\n[Verse]\nOnly tag")
        #expect(blocks.count == 4)
        #expect(blocks[0].tag == "")
        #expect(blocks[1].kind == "chorus")
        #expect(blocks[3].lines == ["Only tag"])
        #expect(LyricsMap.blocks("[Chorus]").first?.tag == "Chorus")
        #expect(LyricsMap.blocks("") == [])
    }

    @Test func linesWithoutSectionsAndWithSectionsAndChorusRepeat() {
        let score = Score(
            ppq: 480,
            tracks: [
                Track(
                    name: "Vocal",
                    notes: [
                        Note(pitch: 60, start: 0, length: 480),
                        Note(pitch: 62, start: 480, length: 480),
                        Note(pitch: 64, start: 960, length: 480),
                        Note(pitch: 65, start: 1440, length: 480),
                    ])
            ])
        let lyrics = "First line\nSecond line"
        let flat = LyricsMap.lines(score: score, lyrics: lyrics, sections: [])
        #expect(flat.count == 2)
        #expect(flat[0].text == "First line")
        #expect(flat.allSatisfy { !$0.section.isEmpty == false })

        let sections = [
            SongSection(name: "Verse", startBar: 1, bars: 1),
            SongSection(name: "Chorus", startBar: 2, bars: 1),
            SongSection(name: "Chorus", startBar: 3, bars: 1),
        ]
        let tagged = "[Verse]\nOne line\n[Chorus]\nSing"
        let mapped = LyricsMap.lines(score: score, lyrics: tagged, sections: sections)
        // The second chorus repeats the last written chorus block.
        #expect(mapped.count == 3)
        #expect(mapped.filter { $0.section == "Chorus" }.count == 2)
        // Missing blocks are skipped, and no lyrics yields nothing.
        let missing = LyricsMap.lines(
            score: score, lyrics: "[Bridge]\nNope",
            sections: [SongSection(name: "Verse", startBar: 1, bars: 1)])
        #expect(missing.isEmpty)
        #expect(LyricsMap.lines(score: score, lyrics: "", sections: []).isEmpty)
    }

    @Test func lyricRowsMapBarsAndLabels() {
        let rows = Lyrics.rows("Line one\n\n  Line two  ", bars: 8)
        #expect(rows.count == 2)
        #expect(rows[0].firstBar == 1)
        #expect(rows[1].barLabel.contains("bars"))
        #expect(Lyrics.rows("", bars: 4).isEmpty)
        let single = Lyrics.rows("Only", bars: 1)
        #expect(single[0].barLabel == "bar 1")
        let issue = ScoreCheck.Issue(severity: .problem, message: "m", bar: 2)
        #expect(issue.severity.label == "Problem")
        #expect(ScoreCheck.Issue.Severity.note.label == "Note")
    }
}

// MARK: - ScoreCheck

@Suite("Score check depth")
struct ScoreCheckDepthTests {
    @Test func emptyScoreReportsNoNotes() {
        let issues = ScoreCheck.issues(in: Score(), backend: .aceMusicFlash)
        #expect(issues.contains { $0.message == "The score has no notes yet." })
    }

    @Test func rangeOverlapAndTrackCountAreReported() {
        let score = Score(
            ppq: 480,
            tracks: [
                Track(
                    name: "Lead",
                    notes: [
                        Note(pitch: 20, start: 0, length: 480),
                        Note(pitch: 60, start: 0, length: 960),
                        Note(pitch: 60, start: 480, length: 480),
                        Note(pitch: 60, start: 800, length: 480),
                        Note(pitch: 60, start: 1100, length: 480),
                        Note(pitch: 100, start: 1920, length: 480),
                    ]),
                Track(name: "Second", notes: [Note(pitch: 64, start: 0, length: 100)]),
                Track(name: "Third", notes: [Note(pitch: 65, start: 0, length: 100)]),
                Track(name: "Fourth", notes: [Note(pitch: 67, start: 0, length: 100)]),
                Track(name: "Fifth", notes: [Note(pitch: 69, start: 0, length: 100)]),
            ])
        let issues = ScoreCheck.issues(in: score, backend: .aceMusicFlash)
        #expect(issues.contains { $0.message.contains("below what") })
        #expect(issues.contains { $0.message.contains("above what") })
        #expect(issues.contains { $0.message.contains("3 notes share") })
        #expect(issues.contains { $0.message.contains("5 tracks") })
        #expect(issues.contains { $0.severity == .problem })
        #expect(issues.contains { $0.severity == .note })
    }

    @Test func singleOverlapIsSingularAndBarIsFound() {
        let track = Track(
            name: "Solo",
            notes: [
                Note(pitch: 60, start: 0, length: 960),
                Note(pitch: 60, start: 1920, length: 480),
            ])
        #expect(ScoreCheck.overlappingPairs(in: track) == 0)
        #expect(ScoreCheck.firstOverlapBar(in: track, ppq: 480) == nil)
        let overlapping = Track(
            name: "Solo",
            notes: [
                Note(pitch: 60, start: 1920, length: 960),
                Note(pitch: 60, start: 2400, length: 480),
            ])
        #expect(ScoreCheck.overlappingPairs(in: overlapping) == 1)
        #expect(ScoreCheck.firstOverlapBar(in: overlapping, ppq: 480) == 1)
        let score = Score(ppq: 480, tracks: [overlapping])
        let issues = ScoreCheck.issues(in: score, backend: .aceMusicFlash)
        #expect(issues.contains { $0.message.contains("1 note share") })
        #expect(ScoreCheck.firstOverlapBar(in: Track(name: "Empty"), ppq: 480) == nil)
    }
}

// MARK: - Arrangement & Project decoding

@Suite("Model decoding depth")
struct ModelDecodingDepthTests {
    @Test func arrangementDefaultsAndEraseAndTrash() throws {
        let effects = try JSONDecoder().decode(
            ChannelEffects.self, from: Data("{}".utf8))
        #expect(effects == ChannelEffects())
        let lane = try JSONDecoder().decode(Lane.self, from: Data("{\"id\":\"\(UUID().uuidString)\",\"name\":\"L\"}".utf8))
        #expect(lane.volume == 1)
        #expect(lane.effects == ChannelEffects())
        let arrangement = try JSONDecoder().decode(Arrangement.self, from: Data("{}".utf8))
        #expect(arrangement.lanes.isEmpty)
        #expect(arrangement.masterGain == 1)
        #expect(arrangement.limiter)

        var model = Arrangement(lanes: [
            Lane(name: "A", clips: [
                Clip(file: "a", start: 0, length: 1),
                Clip(file: "b", start: 2, length: 2, fadeIn: 1),
                Clip(file: "c", start: 5, length: 1),
                Clip(file: "d", start: 10, length: nil),
            ])
        ], loopStart: 0, loopEnd: 0)
        #expect(model.loopRange == 0...10)
        model.erasing(0.5...3.0)
        let clips = model.lanes[0].clips
        // "a" is cut to its head, "b" keeps its tail, "c" and "d" move left.
        #expect(clips.count == 4)
        #expect(clips[0].length == 0.5)
        #expect(clips[1].start == 0.5)
        #expect(clips[2].start == 2.5)
        #expect(clips[3].start == 7.5)
        model.playhead = 0
        #expect(!model.isEmpty)
        #expect(Arrangement().isEmpty)

        var trash = ClipTrash()
        #expect(trash.isEmpty)
        let clip = Clip(file: "x", length: 1)
        let laneID = UUID()
        trash.take(clip, from: laneID)
        #expect(trash.count == 1)
        #expect(trash.items[0].id == clip.id)
        var target = Arrangement(lanes: [Lane(id: laneID, name: "A")])
        trash.restore(into: &target)
        #expect(target.lanes[0].clips.count == 1)
        #expect(trash.isEmpty)
        // A clip whose lane is gone stays in the trash.
        trash.take(clip, from: UUID())
        trash.restore(into: &target)
        #expect(trash.count == 1)
    }

    @Test func projectTakeSectionScoreDefaultsDecode() throws {
        let take = try JSONDecoder().decode(
            Take.self,
            from: Data("{\"id\":\"\(UUID().uuidString)\",\"file\":\"a.wav\"}".utf8))
        #expect(take.prompt == "")
        #expect(take.seconds == 0)
        #expect(!take.starred)

        let section = try JSONDecoder().decode(
            SongSection.self, from: Data("{\"id\":\"\(UUID().uuidString)\"}".utf8))
        #expect(section.name == "Section")
        #expect(section.startBar == 1)
        #expect(section.bars == 4)
        #expect(section.endBar == 4)
        #expect(section.label == "Section · bars 1–4")

        let score = try JSONDecoder().decode(Score.self, from: Data("{\"ppq\":480,\"tempoBPM\":120,\"tracks\":[]}".utf8))
        #expect(score.meter == "4/4")
        #expect(score.chords.isEmpty)
        #expect(score.chord(atBar: 1) == nil)
        let withChords = Score(chords: [0: "C", 4: "G"])
        #expect(withChords.chord(atBar: 2) == "C")
        #expect(withChords.adoptingNotes(of: Score(tempoBPM: 90, meter: "3/4")).tempoBPM == 120)
        #expect(Score(meter: "6/8").beatsPerBar == 6)
        #expect(Score(meter: "bad").beatsPerBar == 4)

        let id = UUID()
        let project = try JSONDecoder().decode(
            Project.self,
            from: Data(
                "{\"id\":\"\(id.uuidString)\",\"title\":\"T\",\"createdAt\":0,\"modifiedAt\":0}"
                    .utf8))
        #expect(project.prompt == "")
        #expect(project.notes == "")
        #expect(project.library == LibraryMetadata())
        #expect(project.settings == GenerationSettings())

        var reused = Project.reusing(project)
        reused.lyrics = "ignored"
        let fresh = Project.reusing(reused)
        #expect(fresh.takes.isEmpty)
        #expect(fresh.title == "T")
    }
}

// MARK: - GenerationSettings, Backend, KeyScale, Localization

@Suite("Settings and labels depth")
struct SettingsLabelsDepthTests {
    @Test func allEnumLabelsDetailsAndDurations() {
        for source in GenerationSource.allCases {
            #expect(!source.label.isEmpty)
            #expect(!source.detail.isEmpty)
            #expect(source.id == source.rawValue)
        }
        for placement in Placement.allCases {
            #expect(!placement.label.isEmpty)
            #expect(placement.id == placement.rawValue)
        }
        for quality in Quality.allCases {
            #expect(!quality.label.isEmpty)
            #expect(!quality.detail.isEmpty)
            #expect(quality.bits > 0)
            #expect(quality.id == quality.rawValue)
        }
        for mode in YueCotMode.allCases {
            #expect(!mode.label.isEmpty)
            #expect(!mode.detail.isEmpty)
            #expect(mode.id == mode.rawValue)
        }
        for role in MagentaRole.allCases {
            #expect(!role.label.isEmpty)
            #expect(role.id == role.rawValue)
        }
        for backend in GenerationBackend.allCases {
            #expect(!backend.label.isEmpty)
            #expect(!backend.detail.isEmpty)
            #expect(backend.id == backend.rawValue)
            let status = BackendStatus(backend: backend, missing: [])
            #expect(status.isAvailable)
            #expect(status.summary == "Ready")
            #expect(status.id == backend)
            let missing = BackendStatus(backend: backend, missing: ["venv"])
            #expect(!missing.isAvailable)
            #expect(missing.summary == "Not installed: venv")
        }
    }

    @Test func durationClampsSecondsAndBars() {
        let settings = GenerationSettings(seconds: 100)
        #expect(settings.duration(tempo: 120) == 100)
        #expect(GenerationSettings(seconds: 0).duration(tempo: 120) == 0.5)
        #expect(GenerationSettings(seconds: 1000).duration(tempo: 120) == 600)
        #expect(GenerationSettings(bars: 8).duration(tempo: 120) == 16)
        #expect(GenerationSettings(bars: 8).duration(tempo: 120, beatsPerBar: 3) == 12)
        #expect(GenerationSettings(bars: 0).duration(tempo: 0) == 0.5)
        #expect(GenerationSettings().duration(tempo: 120) == nil)
    }

    @Test func settingsDecodeDefaultsAndRoundTrip() throws {
        let decoded = try JSONDecoder().decode(GenerationSettings.self, from: Data("{}".utf8))
        #expect(decoded == GenerationSettings())
        var settings = GenerationSettings(
            source: .midi, backend: .yue2, seconds: 30, bars: 8, loop: true, segments: 2,
            placement: .after, repeatToSource: true, crossfade: 0.1, takes: 3,
            transcribeAfter: false, keyScale: "D dorian", quality: .final, steps: 12,
            cfgScale: 7.5, singNotes: true, yueCot: .melody, magentaRole: .bass)
        settings.inputFile = "in.wav"
        let round = try JSONDecoder().decode(
            GenerationSettings.self, from: JSONEncoder().encode(settings))
        #expect(round == settings)
    }

    @Test func keyScaleModesAndCaptions() {
        let dorian = KeyScale.parse("D dorian")
        #expect(dorian?.mode.name == "Dorian")
        #expect(dorian?.engineKey == "C major")
        #expect(dorian?.caption == "D dorian, C major to the model")
        let minor = KeyScale.parse("A minor")
        #expect(minor?.caption == "A minor")
        #expect(KeyScale.modes.first { $0.id == "major" }?.name == "major")
        #expect(KeyScale.modes.first { $0.id == "minor" }?.name == "minor")
        #expect(KeyScale.parse("A bogus") == nil)
        #expect(KeyScale.parse("C major extra") == nil)
    }

    @Test func localizationSwitchesAndFallsBack() {
        defer { Loc.language = .english }
        for language in Language.allCases {
            #expect(!language.label.isEmpty)
            #expect(language.id == language.rawValue)
        }
        #expect(Loc.t("Trash") == "Trash")
        Loc.language = .japanese
        #expect(Loc.t("Trash") == "ゴミ箱")
        #expect(Loc.t("no translation here") == "no translation here")
    }
}

// MARK: - Persistence stores

@Suite("Persistence depth")
struct PersistenceDepthTests {
    @Test func generationQueueLifecycle() throws {
        let directory = try scratch("queue")
        let url = directory.appending(path: "queue.json")
        #expect(GenerationQueue.load(from: url).isEmpty)
        var queue = GenerationQueue()
        #expect(queue.isEmpty)
        #expect(queue.next == nil)
        let projectID = UUID()
        let job = QueuedJob(projectID: projectID, title: "Song")
        queue.add(job)
        queue.add(QueuedJob(projectID: projectID, title: "Duplicate"))
        #expect(queue.jobs.count == 1)
        #expect(queue.next?.title == "Song")
        queue.save(to: url)
        let loaded = GenerationQueue.load(from: url)
        #expect(loaded.jobs.map(\.title) == ["Song"])
        #expect(GenerationQueue.load(from: directory).isEmpty)
        queue.removeJobs(for: projectID)
        #expect(queue.isEmpty)
        queue.add(job)
        queue.remove(job.id)
        #expect(queue.isEmpty)
    }

    @Test func presetStoreLifecycle() throws {
        let directory = try scratch("presets")
        let url = directory.appending(path: "presets.json")
        #expect(PresetStore.load(from: url).presets.isEmpty)
        var store = PresetStore()
        store.put(name: "   ", settings: GenerationSettings())
        #expect(store.presets.isEmpty)
        let settings = GenerationSettings(seconds: 30)
        store.put(name: " Short ", settings: settings)
        #expect(store.presets.map(\.name) == ["Short"])
        store.put(name: "Short", settings: GenerationSettings(seconds: 60))
        #expect(store.presets.count == 1)
        #expect(store.presets[0].settings.seconds == 60)
        store.save(to: url)
        let loaded = PresetStore.load(from: url)
        #expect(loaded.presets.count == 1)
        #expect(PresetStore.load(from: directory).presets.isEmpty)
        let id = loaded.presets[0].id
        store.remove(id)
        #expect(store.presets.isEmpty)
    }

    @Test func projectStoreSavesListsAndExportsMIDI() throws {
        let root = try scratch("projects")
        let store = ProjectStore(root: root)
        #expect(store.list().isEmpty)
        var project = Project(title: "Saved")
        #expect(store.audioURL(for: project) == nil)
        project.audioFile = "mix.wav"
        #expect(store.audioURL(for: project)?.lastPathComponent == "mix.wav")
        let bundle = try store.save(project)
        #expect(FileManager.default.fileExists(atPath: bundle.path))
        // An unreadable bundle is skipped rather than breaking the list.
        try FileManager.default.createDirectory(
            at: root.appending(path: "broken"), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: root.appending(path: "broken/project.json"))
        #expect(store.list().map(\.title) == ["Saved"])

        let midiURL = try store.writeMIDI(project)
        #expect(FileManager.default.fileExists(atPath: midiURL.path))
        let score = try store.loadMIDI(midiURL)
        #expect(score.ppq == project.score.ppq)
        try store.delete(project)
        #expect(store.list().isEmpty)
    }

    @Test func loraStoreSavesListsAddsAndDeletes() throws {
        let root = try scratch("lora")
        let store = LoraStore(root: root)
        #expect(store.list().isEmpty)
        var dataset = LoraDataset(name: "Set", trigger: "x")
        try store.save(dataset)
        // A folder without dataset.json is ignored.
        try FileManager.default.createDirectory(
            at: root.appending(path: "empty"), withIntermediateDirectories: true)
        #expect(store.list().map(\.name) == ["Set"])
        let source = try scratch("sample").appending(path: "clip.wav")
        try Data([1, 2, 3]).write(to: source)
        let name = try store.add(source, to: dataset)
        #expect(name.hasSuffix("clip.wav"))
        dataset.files.append(name)
        try store.save(dataset)
        // A missing source is reported.
        #expect(throws: (any Error).self) {
            _ = try store.add(root.appending(path: "nope.wav"), to: dataset)
        }
        try store.delete(dataset)
        #expect(store.list().isEmpty)
    }

    @Test func reaperProjectTextHasLanesAndItems() {
        let arrangement = Arrangement(lanes: [
            Lane(
                name: "Lead",
                clips: [
                    Clip(
                        file: "a.wav", start: 1, offset: 0.5, length: 2, gain: 0.8, pan: -0.2,
                        fadeIn: 0.1, fadeOut: 0.2, reversed: true, rate: 1.5),
                    Clip(file: "b.wav", start: 0, length: nil),
                ],
                muted: true, solo: true, volume: 0.5, pan: 0.25)
        ])
        let text = ReaperProject.text(
            arrangement, projectName: "P", tempo: 110
        ) { URL(fileURLWithPath: "/audio/\($0)") }
        #expect(text.contains("<REAPER_PROJECT"))
        #expect(text.contains("TEMPO 110.000000 4 4"))
        #expect(text.contains("NAME Lead"))
        #expect(text.contains("MUTESOLO 1 1 0"))
        #expect(text.contains("REVERSE 1"))
        #expect(text.contains("FILE \"/audio/a.wav\""))
        #expect(text.contains("LENGTH 0.010000"))
        #expect(text.hasSuffix(">\n"))
    }
}

// MARK: - Exports, sample maker, cover, a11y, misc

@Suite("Export and media depth")
struct ExportMediaDepthTests {
    @Test func scoreExportFormatsAndRestBeforeFirstNote() throws {
        for format in ScoreExport.Format.allCases {
            #expect(!format.label.isEmpty)
            #expect(!format.fileExtension.isEmpty)
            #expect(format.id == format.rawValue)
        }
        let score = Score(
            ppq: 480,
            tracks: [
                Track(
                    name: "Lead",
                    notes: [
                        Note(pitch: 60, start: 480, length: 480),
                        Note(pitch: 64, start: 1920, length: 480),
                    ]),
                Track(name: "Empty"),
            ])
        let xml = ScoreExport.musicXML(score, title: "T")
        // The leading rest fills the gap before the first note.
        #expect(xml.contains("<rest/>"))
        #expect(xml.contains("<part-name>Empty</part-name>"))
        for format in ScoreExport.Format.allCases {
            #expect(!ScoreExport.encode(score, format: format, title: "T").isEmpty)
        }
    }

    @Test func audioExportLabelsAndFailures() {
        for format in ExportFormat.allCases {
            #expect(!format.label.isEmpty)
            #expect(format.id == format.rawValue)
            #expect(format.fileExtension == format.rawValue)
        }
        #expect(AudioExport.Failure.ffmpeg("boom").description == "ffmpeg: boom")
        #expect(AudioExport.Failure.cannotWrite("/x").description == "cannot write /x")
        let tags = AudioExport.Tags(title: "T")
        #expect(tags.artist == "MusicGenerateEditor")
        #expect(tags.album == "")
        #expect(tags.comment == "")
        _ = AudioExport.ffmpeg()
    }

    @Test func sampleMakerKindsPrepareAndSlice() throws {
        for kind in SampleMaker.Kind.allCases {
            #expect(!kind.label.isEmpty)
            #expect(!kind.detail.isEmpty)
            #expect(!kind.captionPrefix.isEmpty)
            #expect(kind.id == kind.rawValue)
        }
        #expect(SampleMaker.seconds(kind: .oneShot, bpm: 120, bars: 2) == 2)
        #expect(SampleMaker.seconds(kind: .loop, bpm: 120, bars: 2) == 4)
        #expect(SampleMaker.seconds(kind: .loop, bpm: 0, bars: 0) == 12)
        #expect(SampleMaker.seconds(kind: .texture, bpm: 120, bars: 1) == 8)

        // Silent buffer cannot be trimmed, so prepare falls back to it.
        let silent = tone(0.2, amplitude: 0)
        #expect(SampleMaker.trimLeadingSilence(silent) == nil)
        #expect(SampleMaker.prepare(silent, kind: .oneShot, bpm: 120, bars: 1) === silent)

        // Leading silence is trimmed with a pre-roll.
        let delayed = tone(0.5, amplitude: 0)
        for frame in Int(0.2 * 48_000)..<Int(0.5 * 48_000) {
            for channel in 0..<2 {
                delayed.floatChannelData![channel][frame] = 0.5
            }
        }
        let trimmed = try #require(SampleMaker.trimLeadingSilence(delayed))
        #expect(trimmed.frameLength < delayed.frameLength)
        #expect(trimmed.frameLength > 0)
        // A buffer that starts loud is returned as it is.
        let immediate = tone(0.2, amplitude: 0.5)
        #expect(SampleMaker.trimLeadingSilence(immediate)?.frameLength == immediate.frameLength)

        // Loop preparation cuts to whole bars and folds the tail.
        let looped = SampleMaker.prepare(tone(2), kind: .loop, bpm: 120, bars: 1)
        #expect(abs(AudioAssembly.seconds(looped) - 2.0) < 0.2)
        let texture = SampleMaker.prepare(immediate, kind: .texture, bpm: 120, bars: 1)
        #expect(texture === immediate)

        #expect(SampleMaker.cutToWholeBars(immediate, barFrames: 0, bars: 1) === immediate)
        #expect(SampleMaker.cutToWholeBars(immediate, barFrames: 100, bars: 0) === immediate)
        #expect(SampleMaker.cutToWholeBars(immediate, barFrames: 100_000, bars: 1) === immediate)
        let cut = SampleMaker.cutToWholeBars(tone(2), barFrames: 48_000, bars: 1)
        #expect(abs(AudioAssembly.seconds(cut) - 1.0) < 0.01)

        let slice = try #require(SampleMaker.slice(tone(1), from: 0.2, seconds: 0.3))
        #expect(abs(AudioAssembly.seconds(slice) - 0.3) < 0.01)
        #expect(SampleMaker.slice(tone(1), from: 5, seconds: 0.3) == nil)
        #expect(SampleMaker.slice(tone(1), from: 0, seconds: 0) == nil)
    }

    @Test func coverStudioDrawsEveryLayoutAndFace() throws {
        for face in CoverStudio.Face.allCases {
            #expect(!face.label.isEmpty)
            #expect(face.id == face.rawValue)
        }
        #expect(CoverStudio.Layout.named("missing") == CoverStudio.Layout.classic)
        #expect(CoverStudio.Layout.named("band").id == "band")
        let palette = CoverStudio.Palette.forTitle("Song Title")
        #expect(palette.top.0 >= 0 && palette.top.0 <= 1)
        let caption = CoverStudio.caption(
            for: "Title", artist: "Artist", createdAt: Date(), line: "line")
        #expect(!caption.year.isEmpty)
        let hidden = CoverStudio.caption(
            for: "Title", artist: "Artist", createdAt: Date(), line: "line", withCaption: false)
        #expect(hidden.title.isEmpty)
        #expect(hidden.artist.isEmpty)

        for layout in CoverStudio.Layout.all {
            let image = try CoverStudio.image(
                caption, layout: layout, face: .grotesk, palette: palette, size: 96)
            #expect(image.width == 96)
        }
        for face in CoverStudio.Face.allCases {
            let image = try CoverStudio.image(
                caption, layout: .classic, face: face, palette: palette, size: 64)
            #expect(image.height == 64)
        }
        // A very long title at the smallest size makes the fitting loop shrink the text.
        let long = CoverStudio.Caption(
            title: String(repeating: "Long title words ", count: 8),
            artist: "An artist with a long name", year: "2026",
            line: String(repeating: "style line ", count: 12))
        let fitted = try CoverStudio.image(
            long, layout: .classic, face: .grotesk, palette: palette, size: 64)
        #expect(fitted.width == 64)

        let directory = try scratch("cover")
        let url = directory.appending(path: "cover.png")
        try CoverStudio.write(title: "T", subtitle: "S", palette: palette, size: 64, to: url)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test func a11yColoursAndContrast() {
        let light = A11y.nsColor("FFFFFF").usingColorSpace(.sRGB)
        #expect(light?.redComponent == 1)
        #expect(light?.blueComponent == 1)
        let bad = A11y.nsColor("zzzzzz").usingColorSpace(.sRGB)
        #expect(bad?.redComponent == 0)
        #expect(A11y.luminance("000000") == 0)
        #expect(A11y.luminance("FFFFFF") > 0.99)
        #expect(A11y.contrast("000000", "FFFFFF") > 20)
        _ = A11y.adaptive(A11y.light.secondary, A11y.dark.secondary)
        _ = A11y.secondary
        _ = A11y.accent
        _ = A11y.warning
        _ = A11y.star
    }

    @Test func waveformFromFileAndSystemStatus() throws {
        let directory = try scratch("wave")
        let url = directory.appending(path: "tone.wav")
        try AudioAssembly.write(tone(0.2), to: url)
        let peaks = Waveform.peaks(of: url, count: 20)
        #expect(peaks.count == 20)
        #expect(peaks.contains { $0 > 0 })
        #expect(Waveform.peaks(of: directory.appending(path: "missing.wav")).isEmpty)

        let status = SystemStatus.read()
        #expect(status.totalBytes > 0)
        #expect(status.usedBytes <= status.totalBytes)
        #expect(status.totalText.hasSuffix(" GB"))
        #expect(status.availableText.hasSuffix(" GB"))
        #expect(status.usedText.hasSuffix(" GB"))
        #expect(SystemStatus.gigabytes(1_073_741_824) == "1.0 GB")
        let inverted = SystemStatus(
            totalBytes: 1, availableBytes: 10, unifiedMemory: false)
        #expect(inverted.usedBytes == 0)
    }
}

// MARK: - RuntimePaths, GenerationQueue save edge, EngineRunner failures

@Suite("Runtime and runner depth")
struct RuntimeRunnerDepthTests {
    @Test func rootResolutionOrderAndStatus() throws {
        let explicit = RuntimePaths(runtimeRoot: URL(fileURLWithPath: "/explicit"))
        #expect(explicit.location == "/explicit")

        let key = "MGE_RUNTIME"
        let previous = ProcessInfo.processInfo.environment[key]
        setenv(key, "/from-env", 1)
        defer {
            if let previous { setenv(key, previous, 1) } else { unsetenv(key) }
        }
        let fromEnv = RuntimePaths()
        #expect(fromEnv.location == "/from-env")

        unsetenv(key)
        let fallback = RuntimePaths()
        #expect(
            fallback.location == RuntimePaths.savedRoot?.path ?? RuntimePaths.defaultRuntime)
        // A missing runtime reports the interpreter and packages in the status.
        let missing = RuntimePaths(
            runtimeRoot: try scratch("missing-runtime").appending(path: "nope"))
        #expect(!missing.isReachable)
        #expect(missing.installedLanguageModelWidths.isEmpty)
        #expect(!missing.hasMuscriptorWeights)
        #expect(!missing.hasMuscriptor)
        let status = missing.status(of: .aceMusicFlash)
        #expect(!status.isAvailable)
        #expect(status.missing.contains("venv"))
        #expect(missing.backendStatuses.count == GenerationBackend.allCases.count)
    }

    @Test func generationQueueSaveIgnoresUnwritablePath() throws {
        let directory = try scratch("queue-bad")
        let folder = directory.appending(path: "dir")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var queue = GenerationQueue()
        queue.add(QueuedJob(projectID: UUID(), title: "T"))
        // Writing over a directory fails silently.
        queue.save(to: folder)
        #expect(GenerationQueue.load(from: folder).isEmpty)
    }

    @Test func engineRunnerReportsMissingOutputs() async throws {
        // A runtime whose interpreter exists and exits cleanly without writing anything.
        let root = try scratch("empty-runtime")
        let fm = FileManager.default
        let bin = root.appending(path: "venv/bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        let python = bin.appending(path: "python")
        try "#!/bin/sh\nexit 0\n".write(to: python, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        let paths = RuntimePaths(runtimeRoot: root)
        let runner = EngineRunner(paths: paths)
        let destination = try scratch("runner-out")

        let log: @Sendable (String) -> Void = { _ in }
        for backend in GenerationBackend.allCases {
            await #expect(throws: EngineRunner.Failure.self) {
                _ = try await runner.generate(
                    caption: "p", lyrics: "", duration: 1, seed: nil, destination: destination,
                    backend: backend, log: log)
            }
        }
        await #expect(throws: EngineRunner.Failure.self) {
            _ = try await runner.retake(
                session: root.appending(path: "session"), prefix: "X:1\n",
                destination: destination, log: log)
        }
        // The fake interpreter exits cleanly, so transcription returns without producing a file.
        try await runner.transcribe(
            audio: root.appending(path: "in.wav"), output: destination, log: log)
    }
}

// MARK: - DawProject & small helpers

@Suite("DAW and helper depth")
struct DawHelperDepthTests {
    @Test func dawXmlColourBranchesAndZipFailureDescription() {
        #expect(DawProject.Failure.zip("bad").description == "cannot pack the project: bad")
        let lanes = [0.05, 0.2, 0.35, 0.5, 0.65, 0.8, 0.95].enumerated().map { index, hue in
            Lane(
                name: "L\(index)",
                clips: [Clip(file: "a.wav", start: 0, offset: 0.2, length: 1)],
                hue: hue)
        }
        let xml = DawProject.xml(
            Arrangement(lanes: lanes), title: "T", tempo: 120,
            files: { URL(fileURLWithPath: "/\($0)") }
        )
        #expect(xml.contains("<Project"))
        #expect(xml.contains("color=\"FF"))
    }

    @Test func abcWriterFormatsHalfUnitDurations() throws {
        let score = Score(
            ppq: 480, tempoBPM: 120,
            tracks: [
                Track(
                    name: "Lead",
                    notes: [Note(pitch: 60, start: 0, length: 360)])
            ])
        let abc = AbcWriter.encode(score, title: "Half")
        #expect(abc.contains("C6z26|"))
        let decoded = try AbcScore.decode(abc)
        #expect(decoded.tracks.count == 1)
    }

    @Test func notesFromDescriptionsAndCoding() throws {
        #expect(NotesFrom.take(n: 3).cardTitle.contains("3"))
        #expect(NotesFrom.take(n: nil).cardTitle == "Notes from a take")
        #expect(NotesFrom.take(n: 2, title: "Wind").cardTitle.contains("Wind"))
        #expect(NotesFrom.own.cardTitle == "Your notes")
        #expect(NotesFrom.yue.whereText == "written by YuE2")
        #expect(NotesFrom.ace.whereText == "written by ACE Music")
        #expect(NotesFrom.take(n: nil).whereText == "from a take")
        #expect(NotesFrom.take(n: 1).whereText == "from take 1")
        #expect(NotesFrom.track(title: "X").whereText == "from “X”")
        let decoded = try JSONDecoder().decode(
            NotesFrom.self, from: Data("{\"kind\":\"take\",\"n\":2,\"title\":\"  Wind  \"}".utf8))
        #expect(decoded == .take(n: 2, title: "Wind"))
        let blank = try JSONDecoder().decode(
            NotesFrom.self, from: Data("{\"kind\":\"track\",\"title\":\" \"}".utf8))
        #expect(blank == .own)
        let unknown = try JSONDecoder().decode(NotesFrom.self, from: Data("{\"kind\":\"x\"}".utf8))
        #expect(unknown == .own)
        for value: NotesFrom in [.own, .yue, .ace, .take(n: 1), .take(n: nil, title: "T"), .track(title: "S")] {
            let data = try JSONEncoder().encode(value)
            #expect(try JSONDecoder().decode(NotesFrom.self, from: data) == value)
        }
    }

    @Test func inputAnalysisHandlesImageAndAudioEdgeCases() throws {
        let directory = try scratch("analysis")
        // A vivid red-ish image exercises the hue branch.
        let red = directory.appending(path: "red.png")
        let palette = CoverStudio.Palette.forTitle("Warm")
        try CoverStudio.write(title: "Red", subtitle: "Vivid", palette: palette, size: 64, to: red)
        let description = try InputAnalysis.describe(image: red)
        #expect(!description.summary.isEmpty)
        #expect(!description.caption.isEmpty)
        // A missing file throws.
        #expect(throws: (any Error).self) {
            _ = try InputAnalysis.describe(image: directory.appending(path: "none.png"))
        }
        #expect(throws: (any Error).self) {
            _ = try InputAnalysis.describe(audio: directory.appending(path: "none.wav"))
        }
        // A short quiet recording still describes something.
        let quiet = directory.appending(path: "quiet.wav")
        try AudioAssembly.write(tone(0.2, amplitude: 0.001), to: quiet)
        let audioDescription = try InputAnalysis.describe(audio: quiet)
        #expect(!audioDescription.summary.isEmpty)
        #expect(!audioDescription.detail.isEmpty)
    }
}
