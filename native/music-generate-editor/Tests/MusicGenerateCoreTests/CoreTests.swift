import AVFoundation
import AudioToolbox
import Foundation
import Testing

@testable import MusicGenerateCore

struct MidiRoundTripTests {
    @Test func encodeAndDecodeKeepsNotesAndTempo() throws {
        let notes = [
            Note(pitch: 60, start: 0, length: 480, velocity: 100),
            Note(pitch: 64, start: 240, length: 240, velocity: 90),
            Note(pitch: 67, start: 960, length: 960),
        ]
        let score = Score(
            ppq: 480, tempoBPM: 96,
            tracks: [
                Track(name: "Piano", program: 0, notes: notes),
                Track(
                    name: "Drums", program: 0, isDrum: true,
                    notes: [Note(pitch: 36, start: 0, length: 120)]),
            ])
        let decoded = try MidiFile.decode(MidiFile.encode(score))

        #expect(decoded.ppq == 480)
        #expect(abs(decoded.tempoBPM - 96) < 0.01)
        #expect(decoded.tracks.count == 2)
        #expect(decoded.tracks[0].notes.count == 3)
        #expect(decoded.tracks[0].notes.map(\.pitch) == [60, 64, 67])
        #expect(decoded.tracks[0].notes.map(\.start) == [0, 240, 960])
        #expect(decoded.tracks[0].notes.map(\.length) == [480, 240, 960])
        #expect(decoded.tracks[0].notes.map(\.velocity) == [100, 90, 96])
        #expect(decoded.tracks[1].isDrum)
    }

    @Test func rejectsNonMidi() {
        #expect(throws: MidiFile.Failure.self) {
            try MidiFile.decode(Data("not a midi file at all".utf8))
        }
    }

    @Test func emptyScoreStillRoundTrips() throws {
        let decoded = try MidiFile.decode(MidiFile.encode(Score()))
        #expect(decoded.tracks.isEmpty)
        #expect(decoded.ppq == 480)
    }

    @Test func secondsAndTicksAgree() {
        let score = Score(ppq: 480, tempoBPM: 120)
        #expect(abs(score.seconds(forTicks: 480) - 0.5) < 1e-9)
        #expect(score.ticks(forSeconds: 2.0) == 1920)
    }

    @Test func pitchRangeWidensAroundNotes() {
        let score = Score(tracks: [Track(name: "a", notes: [Note(pitch: 60, start: 0, length: 10)])]
        )
        #expect(score.pitchRange == 57...63)
    }
}

struct AbcScoreTests {
    // The header and measure shapes ACE Music V1 Flash writes for a planned song.
    let sample = """
        X:1
        T:
        M:3/4
        L:1/32
        Q:1/4=128
        V: Vocal clef=treble name="Vocal Melody" snm="Vocal"
        V: Ins clef=treble name="Ins Melody" snm="Inst."
        K:Bb
        % intro
        V: Vocal
        z16z4"Bb"z4|
        V: Ins
        z12z2B2f4e4|
        % ties and accidentals
        V: Ins
        c8B16-|B8A4^F4=F4|
        """

    @Test func readsHeaderTempoAndVoices() throws {
        let score = try AbcScore.decode(sample)
        #expect(score.tempoBPM == 128)
        #expect(score.ppq == 480)
        // Only the voice that sounds notes becomes a track.
        #expect(score.tracks.map(\.name) == ["Ins Melody"])
    }

    @Test func tiesExtendOneNoteAndAccidentalsApply() throws {
        let score = try AbcScore.decode(sample)
        let notes = score.tracks[0].notes
        // L:1/32 at ppq 480 makes one unit 60 ticks; the voice opens with z12 z2 of rests.
        #expect(notes.first?.start == 840)
        #expect(notes.first?.pitch == 70)
        #expect(notes.first?.length == 120)
        // B♭ major makes B flat, ^F raises F by one, =F cancels it back.
        let pitches = notes.map(\.pitch)
        #expect(pitches.contains(70))
        #expect(pitches.contains(66))
        #expect(pitches.contains(65))
    }

    @Test func rejectsScoreWithoutNotes() {
        #expect(throws: AbcScore.Failure.self) {
            try AbcScore.decode("X:1\nM:4/4\nK:C\nV: A\nz8|\n")
        }
    }

    @Test func picksLastScoreFromSessionEvents() throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "mge-abc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let events = directory.appending(path: "events.jsonl")
        let early = #"{"event":"abc","text":"X:1\nK:C\nV: A\nC4|\n"}"#
        let late = #"{"event":"abc","text":"X:1\nK:C\nV: A\nG4|\n"}"#
        try "\(early)\n{\"event\":\"stage_end\"}\n\(late)\n".write(
            to: events, atomically: true, encoding: .utf8)

        let score = try #require(try AbcScore.score(inSessionAt: events))
        #expect(score.tracks[0].notes.map(\.pitch) == [67])
    }
}

struct ProjectStoreTests {
    func temporaryStore() throws -> ProjectStore {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "mge-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return ProjectStore(root: root)
    }

    @Test func saveListAndReload() throws {
        let store = try temporaryStore()
        var project = Project(title: "Demo", prompt: "warm jazz")
        project.score = Score(tracks: [
            Track(name: "Piano", notes: [Note(pitch: 61, start: 0, length: 240)])
        ])
        try store.save(project)

        let listed = store.list()
        #expect(listed.count == 1)
        #expect(listed[0].title == "Demo")
        #expect(listed[0].score.tracks[0].notes[0].pitch == 61)
    }

    @Test func writeMIDIProducesReadableFile() throws {
        let store = try temporaryStore()
        let project = Project(
            title: "M",
            score: Score(tracks: [
                Track(name: "Bass", notes: [Note(pitch: 40, start: 0, length: 480)])
            ]))
        let url = try store.writeMIDI(project)
        let score = try store.loadMIDI(url)
        #expect(score.tracks.count == 1)
        #expect(score.tracks[0].notes.count == 1)
    }

    @Test func deleteRemovesBundle() throws {
        let store = try temporaryStore()
        let project = Project(title: "Gone")
        try store.save(project)
        try store.delete(project)
        #expect(store.list().isEmpty)
    }
}

struct AbcWriterTests {
    @Test func writesACompleteScoreTheReaderTakesBack() throws {
        let score = Score(
            ppq: 480, tempoBPM: 92,
            tracks: [
                Track(
                    name: "Keys", program: 0,
                    notes: [
                        Note(pitch: 60, start: 0, length: 480),
                        Note(pitch: 64, start: 480, length: 240),
                        Note(pitch: 67, start: 720, length: 120),
                    ])
            ])
        let abc = AbcWriter.encode(score, title: "Round trip")
        #expect(abc.contains("Q:1/4=92"))
        #expect(abc.contains("name=\"Keys\""))
        // Every bar is closed, which is what ACE's prefix check needs.
        #expect(abc.contains("|"))

        let decoded = try AbcScore.decode(abc)
        #expect(decoded.tempoBPM == 92)
        #expect(decoded.tracks.count == 1)
        #expect(decoded.tracks[0].notes.map(\.pitch) == [60, 64, 67])
        #expect(decoded.tracks[0].notes.map(\.start) == [0, 480, 720])
        #expect(decoded.tracks[0].notes.map(\.length) == [480, 240, 120])
    }

    @Test func keepsAccidentalsAndOctaves() throws {
        let score = Score(tracks: [
            Track(
                name: "Lead",
                notes: [
                    Note(pitch: 61, start: 0, length: 240),
                    Note(pitch: 36, start: 240, length: 240),
                    Note(pitch: 84, start: 480, length: 240),
                ])
        ])
        let decoded = try AbcScore.decode(AbcWriter.encode(score))
        #expect(decoded.tracks[0].notes.map(\.pitch) == [61, 36, 84])
    }
}

struct ScoreEditingTests {
    @Test func trimsToWholeBars() {
        let score = Score(
            ppq: 480,
            tracks: [
                Track(
                    name: "A",
                    notes: [
                        Note(pitch: 60, start: 0, length: 480),
                        Note(pitch: 62, start: 1900, length: 480),
                        Note(pitch: 64, start: 5000, length: 480),
                    ])
            ])
        #expect(score.barCount == 3)
        // A note that starts inside the bar and runs past it is shortened, not dropped.
        let one = score.trimmed(toBars: 1)
        #expect(one.tracks[0].notes.count == 2)
        #expect(one.tracks[0].notes[1].length == 20)
        // Two bars keep the second note whole and drop the one that starts after them.
        let two = score.trimmed(toBars: 2)
        #expect(two.tracks[0].notes.count == 2)
        #expect(two.tracks[0].notes[1].length == 480)
        #expect(two.tracks[0].notes.map(\.pitch) == [60, 62])
    }

    @Test func padsToWholeBars() {
        let score = Score(
            ppq: 480, tracks: [Track(name: "A", notes: [Note(pitch: 60, start: 0, length: 600)])])
        let padded = score.paddedToWholeBars()
        #expect(padded.extent == 480 * 4)
        #expect(padded.barCount == 1)
    }
}

struct PitchNameTests {
    @Test func namesFollowTheLogicConvention() {
        #expect(Pitch.name(for: 60) == "C4")
        #expect(Pitch.name(for: 69) == "A4")
        #expect(Pitch.name(for: 21) == "A0")
        #expect(Pitch.name(for: 0) == "C-1")
        #expect(Pitch.octaveLabel(for: 61) == nil)
        #expect(
            Note(pitch: 64, start: 960, length: 480).description(ppq: 480, tempo: 120).hasPrefix(
                "E4 · bar 1 beat 3.00"))
    }
}

struct AudioAssemblyTests {
    /// A short stereo tone, the shape ACE writes.
    func tone(seconds: Double, frequency: Double = 440) -> AVAudioPCMBuffer {
        let frames = AVAudioFrameCount(seconds * AudioAssembly.format.sampleRate)
        let buffer = AVAudioPCMBuffer(pcmFormat: AudioAssembly.format, frameCapacity: frames)!
        buffer.frameLength = frames
        for channel in 0..<2 {
            for index in 0..<Int(frames) {
                buffer.floatChannelData![channel][index] =
                    Float(sin(2 * .pi * frequency * Double(index) / 48_000)) * 0.2
            }
        }
        return buffer
    }

    @Test func foldRemovesTheCrossfadeFromTheTail() throws {
        let buffer = tone(seconds: 2)
        let folded = try AudioAssembly.fold(buffer, crossfade: 0.25)
        #expect(AudioAssembly.seconds(folded) < 2.0)
        #expect(AudioAssembly.seconds(folded) > 1.7)
    }

    @Test func concatKeepsBothParts() throws {
        let joined = try AudioAssembly.concat(
            [tone(seconds: 1, frequency: 220), tone(seconds: 1)], crossfade: 0)
        #expect(abs(AudioAssembly.seconds(joined) - 2) < 0.01)
    }

    @Test func placePutsTheNewPartBeforeOrAfter() throws {
        let generated = tone(seconds: 1, frequency: 660)
        let source = tone(seconds: 0.5, frequency: 110)
        let before = try AudioAssembly.place(
            generated: generated, source: source, placement: .before, crossfade: 0)
        let after = try AudioAssembly.place(
            generated: generated, source: source, placement: .after, crossfade: 0)
        #expect(abs(AudioAssembly.seconds(before) - 1.5) < 0.01)
        #expect(abs(AudioAssembly.seconds(after) - 1.5) < 0.01)
        // The opening tenth of a second is the generated 660 Hz tone in one and the 110 Hz
        // recording in the other, so counting zero crossings tells them apart.
        func crossings(_ buffer: AVAudioPCMBuffer, frames: Int) -> Int {
            let samples = buffer.floatChannelData![0]
            var count = 0
            for index in 1..<frames where (samples[index] >= 0) != (samples[index - 1] >= 0) {
                count += 1
            }
            return count
        }
        let window = 4800
        #expect(crossings(before, frames: window) > crossings(after, frames: window) * 3)
    }

    @Test func repeatCoversTheTarget() throws {
        let repeated = try AudioAssembly.repeatPart(tone(seconds: 1), toCover: 3.5)
        #expect(abs(AudioAssembly.seconds(repeated) - 4) < 0.01)
    }

    @Test func writeAndReadKeepTheLength() throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "mge-audio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "tone.wav")
        try AudioAssembly.write(tone(seconds: 0.5), to: url)
        let back = try AudioAssembly.read(url)
        #expect(abs(AudioAssembly.seconds(back) - 0.5) < 0.01)
    }
}

/// The exported file has to open in other apps, not just in ours, so Core Audio's own MIDI
/// file reader (the one Music and Logic use) loads it and finds the notes.
struct MidiInteroperabilityTests {
    @Test func coreAudioReadsTheExportedFile() throws {
        let score = Score(
            ppq: 480, tempoBPM: 107,
            tracks: [
                Track(
                    name: "Ins Melody", program: 0,
                    notes: [
                        Note(pitch: 60, start: 0, length: 480),
                        Note(pitch: 67, start: 480, length: 240),
                    ]),
                Track(name: "Bass", program: 33, notes: [Note(pitch: 36, start: 0, length: 960)]),
            ])
        let data = MidiFile.encode(score)

        var sequence: MusicSequence?
        #expect(NewMusicSequence(&sequence) == noErr)
        let unwrapped = try #require(sequence)
        defer { DisposeMusicSequence(unwrapped) }
        #expect(
            MusicSequenceFileLoadData(
                unwrapped, data as CFData, .midiType, MusicSequenceLoadFlags()) == noErr)

        var trackCount: UInt32 = 0
        #expect(MusicSequenceGetTrackCount(unwrapped, &trackCount) == noErr)
        // The two written tracks; the tempo track is reached through the sequence instead.
        #expect(trackCount == 2)

        var noteOns: [UInt8] = []
        for index in 0..<trackCount {
            var track: MusicTrack?
            #expect(MusicSequenceGetIndTrack(unwrapped, index, &track) == noErr)
            var iterator: MusicEventIterator?
            #expect(NewMusicEventIterator(try #require(track), &iterator) == noErr)
            let events = try #require(iterator)
            defer { DisposeMusicEventIterator(events) }
            var hasEvent = DarwinBoolean(false)
            #expect(MusicEventIteratorHasCurrentEvent(events, &hasEvent) == noErr)
            while hasEvent.boolValue {
                var stamp: MusicTimeStamp = 0
                var message = MIDINoteMessage()
                var kind = MusicEventType()
                var size: UInt32 = 0
                var raw: UnsafeRawPointer?
                #expect(MusicEventIteratorGetEventInfo(events, &stamp, &kind, &raw, &size) == noErr)
                if kind == kMusicEventType_MIDINoteMessage, let raw {
                    message = raw.load(as: MIDINoteMessage.self)
                    noteOns.append(message.note)
                }
                #expect(MusicEventIteratorNextEvent(events) == noErr)
                #expect(MusicEventIteratorHasCurrentEvent(events, &hasEvent) == noErr)
            }
        }
        #expect(noteOns.sorted() == [36, 60, 67])
    }
}
