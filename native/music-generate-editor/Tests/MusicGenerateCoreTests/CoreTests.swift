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

    /// A run that wrote no plan must read as "no score this time", so the app can tell a fresh
    /// score from the previous take's and never pass the old notes off as the new take's.
    @Test func aSessionWithoutAPlanHasNoScore() throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "mge-abc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let events = directory.appending(path: "events.jsonl")
        try """
        {"event":"started","seed":21}
        {"event":"stage_end","stage":"music"}
        """.write(to: events, atomically: true, encoding: .utf8)
        #expect(try AbcScore.score(inSessionAt: events) == nil)
        #expect(AbcScore.abcText(inSessionAt: events) == nil)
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

    /// A loop only sounds seamless if the last sample hands over to the first without a step.
    /// Folding moves the tail's material onto the head, so the seam is source[kept-1] -> source[kept]
    /// — the original waveform — instead of a jump back to sample zero.
    @Test func pianoRollTurnsThePageOnceThePlayheadTravelsIt() {
        // Half a screen of ticks: ordinary playback must not scroll on every tick.
        let page = 1920.0
        #expect(PianoRollFollow.shouldTurn(from: 0, to: 100, pageTicks: page) == false)
        #expect(PianoRollFollow.shouldTurn(from: 0, to: 1920, pageTicks: page))
        // A seek backwards or forwards past a page turns at once.
        #expect(PianoRollFollow.shouldTurn(from: 9000, to: 0, pageTicks: page))
        #expect(PianoRollFollow.shouldTurn(from: 0, to: 20000, pageTicks: page))
        // A nonsense page never scrolls, so a tiny window cannot spin the grid.
        #expect(PianoRollFollow.shouldTurn(from: 0, to: 500, pageTicks: 0) == false)
        // A seek made while paused is followed at once, however short it was: no clock will
        // arrive later to move the grid, so waiting for a page would leave it on a stale page.
        #expect(PianoRollFollow.shouldTurn(from: 0, to: 100, pageTicks: page, playing: false))
        #expect(PianoRollFollow.shouldTurn(from: 9000, to: 0, pageTicks: page, playing: false))
        // Standing still is not a seek, so it does not scroll.
        #expect(
            PianoRollFollow.shouldTurn(from: 480, to: 480, pageTicks: page, playing: false) == false
        )
    }

    @Test func foldLeavesNoStepAtTheSeam() throws {
        let buffer = tone(seconds: 2, frequency: 110)
        let folded = try AudioAssembly.fold(buffer, crossfade: 0.25)
        let kept = Int(folded.frameLength)
        let seamStep = abs(
            folded.floatChannelData![0][kept - 1] - folded.floatChannelData![0][0])
        let typical = abs(
            buffer.floatChannelData![0][kept] - buffer.floatChannelData![0][kept - 1])
        // The hand-over is no worse than an ordinary sample-to-sample step in the same tone.
        #expect(seamStep <= typical * 2 + 0.01)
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

    /// The asked-for length is the length written: a long take is cut, a short one is padded.
    @Test func theAskedLengthIsTheLengthWritten() throws {
        func level(_ buffer: AVAudioPCMBuffer, at seconds: Double) -> Float {
            let start = Int(seconds * 48_000)
            var sum: Float = 0
            let count = 480
            for index in start..<(start + count) {
                let value = buffer.floatChannelData![0][index]
                sum += value * value
            }
            return (sum / Float(count)).squareRoot()
        }
        let cut = try AudioAssembly.fit(tone(seconds: 4), toSeconds: 2.5, loop: false)
        #expect(abs(AudioAssembly.seconds(cut) - 2.5) < 0.001)
        let padded = try AudioAssembly.fit(tone(seconds: 1), toSeconds: 3, loop: false)
        #expect(abs(AudioAssembly.seconds(padded) - 3) < 0.001)
        // The pad is silence, so the tone's own seconds keep their level.
        #expect(level(padded, at: 0.25) > 0.05)
        #expect(level(padded, at: 2.5) < 0.001)
        // A loop is filled with the loop, not with silence, and lands exactly on the length.
        let looped = try AudioAssembly.fit(tone(seconds: 1), toSeconds: 3.5, loop: true)
        #expect(abs(AudioAssembly.seconds(looped) - 3.5) < 0.001)
        #expect(level(looped, at: 3.4) > 0.05)
    }

    /// A folded loop fitted to a longer length still hands its last sample to its first without a
    /// step, so a player repeating the file gets no click at the wrap.
    @Test func aFittedLoopHandsOverWithoutAStep() throws {
        // 1.25 s folded by 0.25 s is a one-second loop, so four copies fill four seconds exactly.
        let folded = try AudioAssembly.fold(tone(seconds: 1.25, frequency: 110), crossfade: 0.25)
        let fitted = try AudioAssembly.fit(folded, toSeconds: 4, loop: true)
        let frames = Int(fitted.frameLength)
        #expect(abs(AudioAssembly.seconds(fitted) - 4) < 0.001)
        let seam = abs(fitted.floatChannelData![0][frames - 1] - fitted.floatChannelData![0][0])
        let typical = abs(folded.floatChannelData![0][1] - folded.floatChannelData![0][0])
        #expect(seam <= typical * 2 + 0.01)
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

/// A cover is only useful if every design writes a real PNG, so each layout is drawn once.
@Suite struct CoverStudioTests {
    @Test func everyDesignWritesAPNG() throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "mge-cover-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let palette = CoverStudio.Palette.forTitle("Christmas Song")
        let caption = CoverStudio.Caption(
            title: "Christmas Song", artist: "oc.kacru", year: "2026", line: "warm piano")
        for layout in CoverStudio.Layout.all {
            let url = directory.appending(path: "\(layout.id).png")
            try CoverStudio.write(
                caption, layout: layout, face: .georgia, palette: palette, size: 240, to: url)
            let data = try Data(contentsOf: url)
            // The PNG signature, then the IHDR chunk: a truncated or empty file would fail here.
            #expect(data.count > 100)
            #expect(data.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
        }
        #expect(CoverStudio.Layout.all.count == 15)
        #expect(CoverStudio.Layout.named("ticket").label == "Ticket")
        #expect(CoverStudio.Layout.named("nope").id == "classic")
    }

    /// The studio shows the very image the file gets, and "no caption" draws the design alone.
    @Test func theStudioDrawsTheSameImageTheFileGets() throws {
        let palette = CoverStudio.Palette.forTitle("Christmas Song")
        let made = Date(timeIntervalSince1970: 1_790_000_000)
        let caption = CoverStudio.caption(
            for: "Christmas Song", artist: "oc.kacru", createdAt: made, line: "warm piano")
        #expect(caption.title == "Christmas Song")
        #expect(caption.artist == "oc.kacru")
        #expect(caption.line == "warm piano")
        #expect(caption.year == String(Calendar.current.component(.year, from: made)))
        let bare = CoverStudio.caption(
            for: "Christmas Song", artist: "oc.kacru", createdAt: made, line: "warm piano",
            withCaption: false)
        #expect(bare.title.isEmpty)
        #expect(bare.artist.isEmpty)
        #expect(bare.line.isEmpty)
        let poster = CoverStudio.Layout.named("poster")
        let drawn = try CoverStudio.image(
            caption, layout: poster, face: .menlo, palette: palette, size: 200)
        let plain = try CoverStudio.image(
            bare, layout: poster, face: .menlo, palette: palette, size: 200)
        #expect(drawn.width == 200)
        #expect(drawn.height == 200)
        #expect(plain.width == 200)
        // The words really land on the picture: the two drawings differ in their pixels.
        #expect(drawn.dataProvider?.data != plain.dataProvider?.data)
    }
}

/// The harmony has to survive both the project file and the ABC a cover is generated from.
@Suite struct ChordTests {
    @Test func aBarCarriesTheChordBeforeIt() {
        let score = Score(chords: [0: "Am", 4: "F", 8: "C"])
        #expect(score.chord(atBar: 0) == "Am")
        #expect(score.chord(atBar: 3) == "Am")
        #expect(score.chord(atBar: 4) == "F")
        #expect(score.chord(atBar: 7) == "F")
        #expect(score.chord(atBar: 8) == "C")
        #expect(Score().chord(atBar: 2) == nil)
    }

    @Test func theWriterPutsTheChordInFrontOfItsBar() {
        let notes = [
            Note(pitch: 60, start: 0, length: 480), Note(pitch: 62, start: 1920, length: 480),
        ]
        let score = Score(
            ppq: 480, tempoBPM: 120, tracks: [Track(name: "Lead", notes: notes)],
            chords: [0: "Am", 1: "F"])
        let abc = AbcWriter.encode(score, title: "Test")
        let music = abc.split(separator: "\n").filter { $0.hasSuffix("|") }
        #expect(music.count >= 2)
        #expect(music[0].hasPrefix("\"Am\""))
        #expect(music[1].hasPrefix("\"F\""))
    }

    @Test func anOlderProjectWithoutChordsStillLoads() throws {
        let json = """
            {"ppq":480,"tempoBPM":120,"tracks":[{"id":"\(UUID().uuidString)",\
            "name":"Lead","program":0,"isDrum":false,"notes":[]}]}
            """
        let score = try JSONDecoder().decode(Score.self, from: Data(json.utf8))
        #expect(score.chords.isEmpty)
        #expect(score.tracks.count == 1)
    }
}

/// A check has to point at the bar that needs fixing, or it is just a complaint.
@Suite struct ScoreCheckLocationTests {
    @Test func aPitchOutOfRangePointsAtItsFirstBar() {
        let score = Score(
            ppq: 480, tempoBPM: 120,
            tracks: [
                Track(
                    name: "Lead",
                    notes: [
                        Note(pitch: 60, start: 0, length: 240),
                        Note(pitch: 100, start: 1920, length: 240),
                    ])
            ])
        let issues = ScoreCheck.issues(in: score, backend: .aceMusicFlash)
        let high = issues.first { $0.message.contains("above") }
        #expect(high?.bar == 1)
    }

    @Test func anOverlapPointsAtTheBarItStarts() {
        let track = Track(
            name: "Lead",
            notes: [
                Note(pitch: 60, start: 0, length: 480),
                Note(pitch: 60, start: 240, length: 480),
            ])
        #expect(ScoreCheck.firstOverlapBar(in: track, ppq: 480) == 0)
        let late = Track(
            name: "Lead",
            notes: [
                Note(pitch: 60, start: 1920, length: 480),
                Note(pitch: 60, start: 2000, length: 480),
            ])
        #expect(ScoreCheck.firstOverlapBar(in: late, ppq: 480) == 1)
    }

    @Test func aCleanScoreHasNoBarToJumpTo() {
        let score = Score(
            ppq: 480, tempoBPM: 120,
            tracks: [Track(name: "Lead", notes: [Note(pitch: 60, start: 0, length: 240)])])
        let issues = ScoreCheck.issues(in: score, backend: .aceMusicFlash)
        #expect(issues.allSatisfy { $0.bar == nil })
    }

}

struct TakeErrorTests {
    @Test func aMissingModuleReadsAsNotInstalledBeforeMemory() {
        let said = "ACE-Step 1.5 is not installed here: No module named 'acestep' (out of memory)"
        let failure = TakeError.describe(said)
        #expect(failure.kind == .notInstalled)
        #expect(failure.known)
        #expect(failure.raw == said)
        #expect(failure.title == "The engine is not installed")
    }

    @Test func aFullDiskAndAStoppedRunReadDifferently() {
        #expect(TakeError.describe("OSError: No space left on device").kind == .noSpace)
        #expect(TakeError.describe("CancellationError()").kind == .cancelled)
        #expect(TakeError.describe("no music.wav was written under /x").kind == .noAudio)
    }

    @Test func anUnknownTextKeepsTheEnginesWordsAndNoAdviceKey() {
        let failure = TakeError.describe("something new went wrong")
        #expect(failure.kind == .unknown)
        #expect(!failure.known)
        #expect(failure.raw == "something new went wrong")
        #expect(!failure.title.isEmpty && !failure.advice.isEmpty)
    }

    @Test func aProjectKeepsItsLastFailureAndAnOldOneOpensWithoutIt() throws {
        let failed = Project(title: "Failed", lastError: "boom")
        let back = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(failed))
        #expect(back.lastError == "boom")

        let old = Project(title: "Old")
        var json =
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(old))
            as! [String: Any]
        json.removeValue(forKey: "lastError")
        let opened = try JSONDecoder().decode(
            Project.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(opened.lastError == nil)
    }
}

struct AbcRetakeTests {
    @Test func cutsBeforeTheBarAskedFor() throws {
        let abc = """
            X:1
            M:4/4
            L:1/4
            K:C
            C D E F | G A B c | d e f g |

            """
        let cut = try #require(AbcRetake.cutBefore(abc, keep: 2))
        #expect(cut.bars == 2)
        #expect(cut.prefix.hasSuffix("G A B c |"))
        #expect(abc.hasPrefix(cut.prefix))
    }

    /// ACE writes its voices in blocks, so the first place every voice has finished a bar is the
    /// end of the first block: fewer bars than that cannot be kept.
    @Test func blockedVoicesCannotBeCutInsideABlock() throws {
        let abc = """
            X:1
            M:4/4
            L:1/4
            K:C
            V:Vocal
            C D E F | G A B c | d e f g | a b c d |
            V:Ins
            C E G c | E G c e | G c e g | c e g c |

            """
        #expect(AbcRetake.cutBefore(abc, keep: 3) == nil)
        let cut = try #require(AbcRetake.cutBefore(abc, keep: 4))
        #expect(cut.bars == 4)
        #expect(cut.prefix.hasSuffix("c e g c |\n"))
    }

    @Test func nothingWhenTheBarsAreNotAllThere() {
        let abc = """
            X:1
            M:4/4
            L:1/4
            K:C
            C D E F |

            """
        // More bars than the score has keeps the whole score: nothing is written again.
        #expect(AbcRetake.cutBefore(abc, keep: 9)?.bars == 1)
        #expect(AbcRetake.cutBefore(abc, keep: 0) == nil)
        #expect(AbcRetake.cutBefore("no header here", keep: 1) == nil)
    }

    /// A bar with no boundary of its own must still redo something: the nearest place above it is
    /// used, so pressing "redo from bar 1" is never a no-op.
    @Test func aBarWithoutItsOwnCutSnapsToTheNearestOne() throws {
        let abc = """
            X:1
            L:1/4
            K:C
            V: A
            C D E F | G A B c | c B A G | F E D C |

            """
        #expect(AbcRetake.cutBefore(abc, keep: 1) != nil)
        #expect(AbcRetake.nearestCut(abc, keep: 1)?.bars == 1)
        #expect(AbcRetake.nearestCut("no header here", keep: 4) == nil)

        // The engine writes its voices in blocks of four, so a real score has no boundary at its
        // first bars at all: asking for one must still find the block above it.
        let blocked = """
            X:1
            L:1/32
            K:G
            V: Vocal
            Z|"C"z32|"D"z32|"Em7"z32|
            V: Ins
            z16z6d'2d'2a2g2d2|g4a4d'4a8g4a4d'4|a8g4a8b8d'2a2|g4a4d'4a8g4a4d'4|
            V: Vocal
            "Em7"z32|"C"z32|"D"z32|"Em7"z32|
            V: Ins
            a8g4a8b8d'2a2|g16z4f4g4d'4-|d'16-d'4c'4b4g4-|g12a16b4-|

            """
        #expect(AbcRetake.cutBefore(blocked, keep: 1) == nil)
        #expect(AbcRetake.cutBefore(blocked, keep: 4)?.bars == 4)
        #expect(AbcRetake.nearestCut(blocked, keep: 1)?.bars == 4)
        #expect(AbcRetake.nearestCut(blocked, keep: 4)?.bars == 4)
    }

    @Test func aWholeBarRestClosesItsBars() throws {
        let abc = """
            X:1
            M:4/4
            L:1/4
            K:C
            Z4 | C D E F |

            """
        let cut = try #require(AbcRetake.cutBefore(abc, keep: 4))
        #expect(cut.bars == 4)
        #expect(cut.prefix.hasSuffix("Z4 |"))
    }

    @Test func aVoiceThatComesInLaterKeepsNothingBeforeIt() throws {
        let abc = """
            X:1
            M:4/4
            L:1/4
            K:C
            G A B c |
            V:Ins
            C E G c |

            """
        let cut = try #require(AbcRetake.cutBefore(abc, keep: 3))
        #expect(cut.bars == 1)
        #expect(cut.prefix.hasSuffix("C E G c |\n"))
    }
}

struct NotesDriftTests {
    @Test func comparedLinesDropTagsCaseAndPunctuation() {
        let lines = NotesDrift.comparedLines(
            "[VerseA]\nHold the line, TONIGHT!\n\n(I) don't know\n")
        #expect(lines == ["hold the line tonight", "i dont know"])
    }

    @Test func aChangeOfWordsAloneIsOnlySaid() {
        let base = NotesDrift.Text(
            lyrics: "[Verse]\nHold the line tonight\nWe are running out of time",
            style: "warm piano trio")
        let wordsOnly = NotesDrift.Text(
            lyrics: "[Verse]\nSing another melody\nAnd forget the words we had",
            style: "warm piano trio")
        #expect(NotesDrift.change(base: base, now: wordsOnly) == .drift)
        let both = NotesDrift.Text(
            lyrics: wordsOnly.lyrics, style: "hard industrial metal, distorted")
        #expect(NotesDrift.change(base: base, now: both) == .aside)
        #expect(NotesDrift.change(base: base, now: base) == .none)
    }

    @Test func notesWaitingForWordsAreNoChange() {
        let waiting = NotesDrift.Text(lyrics: "", style: "warm piano trio")
        let written = NotesDrift.Text(
            lyrics: "[Verse]\nHold the line tonight\nWe are running out of time",
            style: "warm piano trio")
        #expect(NotesDrift.change(base: waiting, now: written) == .none)
        #expect(
            NotesDrift.change(
                base: written, now: NotesDrift.Text(lyrics: "", style: "warm piano trio")) == .none)
    }

    @Test func aSingleRewrittenLineIsNoDrift() {
        let base = NotesDrift.Text(
            lyrics:
                "[Verse]\nHold the line tonight\nWe are running out of time\nSing it again\nLa la la",
            style: "warm piano trio")
        let oneLine = NotesDrift.Text(
            lyrics:
                "[Verse]\nHold the line tonight\nWe are running out of time\nSing it again\nLa la la la",
            style: "warm piano trio")
        #expect(NotesDrift.lyricsDrifted(base: base.lyrics, now: oneLine.lyrics) == false)
    }

    @Test func aTagAddedToTheStyleIsNoChange() {
        #expect(
            NotesDrift.styleChanged(base: "warm piano trio", now: "warm piano trio, slow") == false)
        #expect(
            NotesDrift.styleChanged(base: "warm piano trio", now: "hard industrial metal") == true)
        #expect(NotesDrift.styleChanged(base: "", now: "warm piano trio") == false)
        #expect(NotesDrift.styleChanged(base: "warm piano trio", now: "") == false)
    }
}
