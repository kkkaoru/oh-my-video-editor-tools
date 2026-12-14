import AVFoundation
import Foundation
import MusicGenerateCore
import Testing

@testable import MusicGenerateCore

/// A short tone, so a mix can be rendered and measured without any real recording.
private func tone(_ seconds: Double, frequency: Double = 440, amplitude: Float = 0.5)
    -> AVAudioPCMBuffer
{
    let format = AudioAssembly.format
    let frames = AVAudioFrameCount(seconds * format.sampleRate)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    for channel in 0..<2 {
        let samples = buffer.floatChannelData![channel]
        for frame in 0..<Int(frames) {
            samples[frame] =
                amplitude * Float(sin(2 * .pi * frequency * Double(frame) / format.sampleRate))
        }
    }
    return buffer
}

@Suite("Library")
struct LibraryTests {
    private func project(
        _ title: String, favourite: Bool = false, tags: [String] = [],
        collections: [String] = [], trashed: Date? = nil, modified: TimeInterval = 0
    ) -> Project {
        var project = Project(title: title, prompt: "\(title) prompt")
        project.library = LibraryMetadata(
            favourite: favourite, tags: tags, collections: collections, trashedAt: trashed)
        project.modifiedAt = Date(timeIntervalSince1970: modified)
        return project
    }

    @Test func searchFindsEveryWordAnywhere() {
        let songs = [
            project("Rainy Window", tags: ["lofi"]),
            project("Bright Brass", collections: ["Album"]),
        ]
        #expect(LibraryQuery.apply(songs, search: "rainy").map(\.title) == ["Rainy Window"])
        #expect(LibraryQuery.apply(songs, search: "lofi").map(\.title) == ["Rainy Window"])
        #expect(LibraryQuery.apply(songs, search: "rainy lofi").count == 1)
        #expect(LibraryQuery.apply(songs, search: "rainy brass").isEmpty)
    }

    @Test func filtersSplitFavouritesAndTrash() {
        let songs = [
            project("Kept", favourite: true, modified: 2),
            project("Plain", modified: 1),
            project("Gone", trashed: Date(), modified: 3),
        ]
        #expect(LibraryQuery.apply(songs, filter: .all).map(\.title) == ["Kept", "Plain"])
        #expect(LibraryQuery.apply(songs, filter: .favourites).map(\.title) == ["Kept"])
        #expect(LibraryQuery.apply(songs, filter: .trash).map(\.title) == ["Gone"])
    }

    @Test func newestComesFirst() {
        let songs = [project("Old", modified: 1), project("New", modified: 9)]
        #expect(LibraryQuery.apply(songs).map(\.title) == ["New", "Old"])
    }

    @Test func aDayRangeNarrowsTheLibraryToThoseDays() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let today = calendar.startOfDay(for: now)
        func song(_ title: String, daysAgo: Int) -> Project {
            var project = project(title, modified: Double(10 - daysAgo))
            project.createdAt = calendar.date(byAdding: .day, value: -daysAgo, to: today) ?? today
            return project
        }
        let songs = [
            song("Today", daysAgo: 0), song("Three days ago", daysAgo: 3),
            song("Ten days ago", daysAgo: 10),
        ]
        let week = LibraryDatePreset.week.days(now: now, calendar: calendar)
        #expect(
            LibraryQuery.apply(songs, from: week?.from, to: week?.to, now: now, calendar: calendar)
                .map(\.title) == ["Today", "Three days ago"])
        let day = LibraryDatePreset.today.days(now: now, calendar: calendar)
        #expect(
            LibraryQuery.apply(songs, from: day?.from, to: day?.to, now: now, calendar: calendar)
                .map(\.title) == ["Today"])
        // One bound alone leaves the other side open.
        #expect(
            LibraryQuery.apply(songs, from: songs[1].createdAt, now: now, calendar: calendar)
                .map(\.title) == ["Today", "Three days ago"])
        #expect(LibraryDatePreset.all.days(now: now, calendar: calendar) == nil)
    }

    @Test func collectionAndTagNarrowTheList() {
        let songs = [
            project("A", tags: ["drums"], collections: ["Demo"]),
            project("B", tags: ["bass"], collections: ["Demo"]),
        ]
        #expect(LibraryQuery.apply(songs, collection: "Demo").count == 2)
        #expect(LibraryQuery.apply(songs, tag: "bass").map(\.title) == ["B"])
        #expect(LibraryQuery.collections(in: songs) == ["Demo"])
        #expect(LibraryQuery.tags(in: songs) == ["bass", "drums"])
    }

    @Test func trashExpiresAfterThirtyDays() {
        let now = Date(timeIntervalSince1970: 4_000_000)
        let fresh = project("Fresh", trashed: now.addingTimeInterval(-60))
        let stale = project(
            "Stale", trashed: now.addingTimeInterval(-31 * 24 * 3600))
        #expect(LibraryQuery.expired([fresh, stale], now: now).map(\.title) == ["Stale"])
    }
}

@Suite("Arrangement")
struct ArrangementTests {
    private func writeTone(_ directory: URL, name: String, seconds: Double) throws -> URL {
        let url = directory.appending(path: name)
        try AudioAssembly.write(tone(seconds), to: url)
        return url
    }

    @Test func clipsAddUpToTheArrangementLength() {
        let arrangement = Arrangement(lanes: [
            Lane(name: "A", clips: [Clip(file: "a.wav", start: 0, length: 4)]),
            Lane(name: "B", clips: [Clip(file: "b.wav", start: 6, length: 2)]),
        ])
        #expect(arrangement.duration == 8)
        #expect(!arrangement.isEmpty)
        #expect(Arrangement().isEmpty)
    }

    @Test func muteAndSoloDecideWhatIsHeard() {
        var arrangement = Arrangement(lanes: [
            Lane(name: "A"),
            Lane(name: "B", muted: true),
        ])
        #expect(arrangement.isAudible(arrangement.lanes[0]))
        #expect(!arrangement.isAudible(arrangement.lanes[1]))
        arrangement.lanes[1].muted = false
        arrangement.lanes[1].solo = true
        #expect(arrangement.hasSolo)
        #expect(!arrangement.isAudible(arrangement.lanes[0]))
        #expect(arrangement.isAudible(arrangement.lanes[1]))
    }

    @Test func mixdownPlacesAClipWhereItStarts() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "mge-mix-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try writeTone(directory, name: "a.wav", seconds: 1)

        let arrangement = Arrangement(lanes: [
            Lane(name: "A", clips: [Clip(file: "a.wav", start: 1, length: 1)])
        ])
        let mix = try Mixdown.render(arrangement) { directory.appending(path: $0) }
        let sampleRate = AudioAssembly.format.sampleRate
        #expect(Double(mix.frameLength) / sampleRate > 1.9)

        // The first second is silence and the second is the tone.
        let samples = mix.floatChannelData![0]
        let head = (0..<Int(sampleRate / 2)).map { abs(samples[$0]) }.max() ?? 1
        let body =
            (Int(sampleRate * 1.1)..<Int(sampleRate * 1.8)).map { abs(samples[$0]) }.max() ?? 0
        #expect(head < 0.01)
        #expect(body > 0.2)
    }

    @Test func aFullyMutedArrangementRendersNothing() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "mge-mix-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try writeTone(directory, name: "a.wav", seconds: 1)

        // Nothing audible is an error rather than a silent file, so the UI can say why.
        let arrangement = Arrangement(lanes: [
            Lane(name: "A", clips: [Clip(file: "a.wav", start: 0, length: 1)], muted: true)
        ])
        #expect(throws: (any Error).self) {
            try Mixdown.render(arrangement) { directory.appending(path: $0) }
        }
    }

    @Test func reversedClipPlaysBackwards() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "mge-mix-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func mark(_ step: String) {
            _ = step
        }
        mark("directory")

        // A ramp makes the direction visible: loud at the end, quiet at the start.
        let format = AudioAssembly.format
        let frames = AVAudioFrameCount(format.sampleRate)
        let ramp = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        ramp.frameLength = frames
        for channel in 0..<2 {
            let samples = ramp.floatChannelData![channel]
            for frame in 0..<Int(frames) {
                samples[frame] = Float(frame) / Float(frames)
            }
        }
        mark("ramp")
        try AudioAssembly.write(ramp, to: directory.appending(path: "r.wav"))
        mark("written")

        func render(reversed: Bool) throws -> AVAudioPCMBuffer {
            let arrangement = Arrangement(lanes: [
                Lane(
                    name: "R",
                    clips: [Clip(file: "r.wav", start: 0, length: 1, reversed: reversed)])
            ])
            return try Mixdown.render(arrangement) { directory.appending(path: $0) }
        }
        mark("before forward")
        // The buffer must be held: reading through a temporary's `floatChannelData` after the
        // temporary is released is a use-after-free.
        let forwardMix = try render(reversed: false)
        mark("before backward")
        let backwardMix = try render(reversed: true)
        mark("both rendered")
        let forward = forwardMix.floatChannelData![0][100]
        let backward = backwardMix.floatChannelData![0][100]
        #expect(forward < backward)
    }

    @Test func overlappingClipsOnOneLaneCrossfadeTheirSeam() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "mge-xfade-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // A ramp makes the sum readable: half a crossfade is half the level.
        let format = AudioAssembly.format
        let frames = AVAudioFrameCount(format.sampleRate)
        let ramp = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        ramp.frameLength = frames
        for channel in 0..<2 {
            let samples = ramp.floatChannelData![channel]
            for frame in 0..<Int(frames) { samples[frame] = Float(frame) / Float(frames) }
        }
        try AudioAssembly.write(ramp, to: directory.appending(path: "a.wav"))
        try AudioAssembly.write(ramp, to: directory.appending(path: "b.wav"))

        let overlapping = [
            Clip(file: "a.wav", start: 0, length: 1),
            Clip(file: "b.wav", start: 0.5, length: 1),
        ]
        let shaped = Mixdown.crossfaded(overlapping)
        #expect(abs(shaped[0].fadeOut - 0.5) < 1e-9)
        #expect(abs(shaped[1].fadeIn - 0.5) < 1e-9)

        // A fade the user set stays; clips that do not overlap get none.
        let kept = Mixdown.crossfaded([
            Clip(file: "a.wav", start: 0, length: 1, fadeOut: 0.1),
            Clip(file: "b.wav", start: 2, length: 1),
        ])
        #expect(kept[0].fadeOut == 0.1)
        #expect(kept[1].fadeIn == 0)

        let mix = try Mixdown.render(
            Arrangement(lanes: [Lane(name: "A", clips: overlapping)])
        ) { directory.appending(path: $0) }
        let samples = mix.floatChannelData![0]
        // Centre pan applies at the clip and again at the lane (cos(pi/4) twice = 0.5), so a
        // crossfaded seam sums to 0.25 where an uncrossfaded one would reach 0.5.
        let seam = abs(samples[Int(format.sampleRate * 0.75)])
        #expect(seam > 0.20 && seam < 0.30)
    }

    @Test func aStemCarriesItsLaneAndLastsTheWholeSong() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "mge-stem-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // A flat 0.5 makes the lane's own gain and pan readable in the stem.
        let format = AudioAssembly.format
        let frames = AVAudioFrameCount(format.sampleRate)
        let flat = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        flat.frameLength = frames
        for channel in 0..<2 {
            let samples = flat.floatChannelData![channel]
            for frame in 0..<Int(frames) { samples[frame] = 0.5 }
        }
        try AudioAssembly.write(flat, to: directory.appending(path: "a.wav"))

        let lane = Lane(name: "A", clips: [Clip(file: "a.wav", start: 0, length: 1)], volume: 0.5)
        let stem = try Mixdown.renderLane(lane, duration: 2) { directory.appending(path: $0) }
        let samples = try #require(stem?.floatChannelData)
        // As long as the song, not as long as the clip, so stems line up in the DAW.
        #expect(Int(stem?.frameLength ?? 0) == Int((2 * format.sampleRate).rounded()))
        // Centre pan applies at the clip and again at the lane (0.7071 twice = 0.5), and the lane
        // sits at half level, so a flat 0.5 reads 0.125.
        let level = samples[0][Int(format.sampleRate / 4)]
        #expect(abs(level - 0.125) < 0.01)
        // Past the clip there is nothing to add.
        #expect(abs(samples[0][Int(format.sampleRate * 1.5)]) < 1e-6)
    }

    @Test func decodingAnOldProjectKeepsItsLanes() throws {
        let json = """
            {"lanes":[{"id":"\(UUID().uuidString)","name":"Song","clips":[{"id":"\(UUID().uuidString)",
            "file":"audio.wav","start":0}],"volume":1,"pan":0,"muted":false,"solo":false,"hue":0.5}],
            "playhead":3}
            """
        let arrangement = try JSONDecoder().decode(
            Arrangement.self, from: Data(json.utf8))
        #expect(arrangement.lanes.count == 1)
        #expect(arrangement.playhead == 3)
        #expect(arrangement.grid == 0)
    }
}

@Suite("Prompt assistant")
struct PromptAssistantTests {
    @Test func readsLabelledReply() throws {
        let parsed = try #require(
            PromptAssistant.parse("CAPTION: warm lo-fi, dusty piano, 82 BPM\nTITLE: Rainy Window"))
        #expect(parsed.caption == "warm lo-fi, dusty piano, 82 BPM")
        #expect(parsed.title == "Rainy Window")
    }

    @Test func fallsBackToProseWhenTheModelIgnoresTheShape() throws {
        let parsed = try #require(
            PromptAssistant.parse(
                "Genre: lo-fi, Instruments: piano, Mood: melancholic, Tempo: slow."))
        #expect(parsed.caption.contains("lo-fi"))
        #expect(parsed.title.isEmpty)
    }

    @Test func rejectsAnEmptyReply() {
        #expect(PromptAssistant.parse("   \n\n") == nil)
    }

    @Test func readsTheWholeSongFromOneReply() {
        let reply = """
            TITLE: Rainy Window
            CAPTION: warm lo-fi hip hop, dusty piano, soft brushes, 82 BPM
            SECTIONS: Intro, Verse, Chorus, Outro
            [Intro]
            (instrumental)
            [Verse]
            the rain on the glass
            [Chorus]
            hold the line tonight
            """
        let made = IdeaComposition.parse(reply)
        #expect(made.title == "Rainy Window")
        #expect(made.caption.hasPrefix("warm lo-fi"))
        #expect(made.sections == ["Intro", "Verse", "Chorus", "Outro"])
        #expect(made.lyrics.hasPrefix("[Intro]"))
        #expect(!made.isEmpty)
    }

    @Test func theSectionsComeFromTheSheetWhenTheModelLeavesThemOut() {
        let reply = """
            **TITLE:** Drift
            **[Verse]**
            one line
            [Chorus]
            another
            [Verse]
            again
            """
        let made = IdeaComposition.parse(reply)
        #expect(made.title == "Drift")
        // Each section is listed once, in the order it first appears, and the bold header still reads.
        #expect(made.sections == ["Verse", "Chorus"])
        #expect(IdeaComposition.parse("no labels here").isEmpty)
    }
}

@Suite("Audio export")
struct AudioExportTests {
    @Test func writesEachFormatAndKeepsTheLength() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "mge-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mix = tone(2)
        for format in ExportFormat.allCases {
            let url = directory.appending(path: "mix.\(format.fileExtension)")
            try AudioExport.write(
                mix, to: url, format: format,
                tags: AudioExport.Tags(title: "T", album: "A", comment: "C"), cover: nil)
            #expect(FileManager.default.fileExists(atPath: url.path))
            let seconds = (try? AudioAssembly.seconds(AudioAssembly.read(url))) ?? 0
            #expect(abs(seconds - 2) < 0.35, "\(format.label) kept \(seconds) s")
        }
    }

    @Test func everyFormatSaysWhatItIsFor() {
        let details = ExportFormat.allCases.map(\.detail)
        #expect(details.allSatisfy { !$0.isEmpty })
        #expect(Set(details).count == details.count)
    }
}

@Suite struct ScoreExportTests {
    private func score() -> Score {
        Score(
            ppq: 480, tempoBPM: 120,
            tracks: [
                Track(
                    name: "Lead",
                    notes: [
                        Note(pitch: 60, start: 0, length: 480),
                        Note(pitch: 64, start: 480, length: 240),
                    ]),
                Track(name: "Drums", isDrum: true, notes: [Note(pitch: 36, start: 0, length: 120)]),
            ])
    }

    @Test func everyFormatWritesSomethingItCanReadBack() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "mge-score-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        for format in ScoreExport.Format.allCases {
            let url = directory.appending(path: "s.\(format.fileExtension)")
            try ScoreExport.write(score(), format: format, title: "T & <x>", to: url)
            switch format {
            case .midi:
                // A MIDI file is binary, so it is read as data, not text.
                let decoded = try MidiFile.decode(Data(contentsOf: url))
                #expect(decoded.ppq == 480)
                #expect(decoded.tracks.count == 2)
            case .abc:
                let text = try String(contentsOf: url, encoding: .utf8)
                #expect(!text.isEmpty, "\(format.label) is empty")
                #expect(text.contains("K:C"))
                #expect(try AbcScore.decode(text).tracks.count == 2)
            case .musicXML:
                let text = try String(contentsOf: url, encoding: .utf8)
                #expect(!text.isEmpty, "\(format.label) is empty")
                #expect(text.contains("<score-partwise"))
                // The title's ampersand must be escaped or the file is not valid XML.
                #expect(text.contains("T &amp; &lt;x&gt;"))
                #expect(text.contains("<divisions>1920</divisions>"))
            }
        }
    }

    @Test func musicXMLKeepsEachNoteAndFillsTheBar() throws {
        let xml = ScoreExport.musicXML(score(), title: "T")
        #expect(xml.components(separatedBy: "<pitch>").count - 1 == 2)
        #expect(xml.contains("<unpitched>"))
        // Bar one is 4 beats: two notes and the rest that closes it.
        #expect(xml.contains("<rest/>"))
    }
}

@Suite struct TempoTests {
    /// A click track: a short burst every `seconds`.
    private func clicks(seconds: Double, bpm: Double, length: Double = 8) -> AVAudioPCMBuffer {
        let format = AudioAssembly.format
        let frames = AVAudioFrameCount(length * format.sampleRate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let interval = Int(60.0 / bpm * format.sampleRate)
        let burst = Int(0.01 * format.sampleRate)
        for channel in 0..<2 {
            let samples = buffer.floatChannelData![channel]
            for index in 0..<Int(frames) { samples[index] = 0 }
            var start = 0
            while start < Int(frames) {
                for index in start..<min(Int(frames), start + burst) {
                    samples[index] = 0.8
                }
                start += interval
            }
        }
        _ = seconds
        return buffer
    }

    @Test func detectsTheTempoOfAClickTrack() throws {
        for bpm in [90.0, 120.0, 140.0] {
            let detected = try #require(Tempo.detectBPM(clicks(seconds: 0, bpm: bpm)))
            #expect(abs(detected - bpm) < 3, "wanted \(bpm), heard \(detected)")
        }
    }

    @Test func silenceHasNoTempo() {
        let format = AudioAssembly.format
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000)!
        buffer.frameLength = 48_000
        #expect(Tempo.detectBPM(buffer) == nil)
    }

    @Test func stretchingChangesLengthAndKeepsPitch() throws {
        let source = tone(1, frequency: 220)
        let stretched = Tempo.stretch(source, ratio: 2)
        let seconds = Double(stretched.frameLength) / AudioAssembly.format.sampleRate
        #expect(abs(seconds - 2) < 0.1, "got \(seconds) s")

        // A single tone must still cross zero about the same number of times: the pitch is kept.
        func crossings(_ buffer: AVAudioPCMBuffer) -> Int {
            guard let data = buffer.floatChannelData else { return 0 }
            var count = 0
            for index in 1..<Int(buffer.frameLength)
            where (data[0][index - 1] < 0) != (data[0][index] < 0) { count += 1 }
            return count
        }
        let ratio = Double(crossings(stretched)) / Double(crossings(source))
        #expect(abs(ratio - 2) < 0.2, "crossing ratio \(ratio)")
    }

    @Test func ratioMapsSourceTempoOntoTarget() {
        #expect(Tempo.ratio(source: 90, target: 180) == 2)
        #expect(Tempo.ratio(source: 0, target: 120) == 1)
    }
}

@Suite struct SampleMakerTests {
    /// Silence, then a burst: the shape a one-shot comes back in.
    private func delayedBurst(silence: Double = 0.5, total: Double = 2) -> AVAudioPCMBuffer {
        let format = AudioAssembly.format
        let frames = AVAudioFrameCount(total * format.sampleRate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let start = Int(silence * format.sampleRate)
        for channel in 0..<2 {
            let samples = buffer.floatChannelData![channel]
            for index in 0..<Int(frames) {
                samples[index] = index >= start ? 0.6 : 0
            }
        }
        return buffer
    }

    @Test func aOneShotStartsOnItsAttack() throws {
        let buffer = delayedBurst()
        let trimmed = try #require(SampleMaker.trimLeadingSilence(buffer))
        let seconds = Double(trimmed.frameLength) / AudioAssembly.format.sampleRate
        // The silence is gone, and the 5 ms pre-roll keeps the attack intact.
        #expect(abs(seconds - 1.5) < 0.02, "kept \(seconds) s")
        // The pre-roll is still silent; the burst arrives right after it.
        let preroll = Int(0.005 * AudioAssembly.format.sampleRate)
        #expect(trimmed.floatChannelData![0][preroll + 1] > 0)
    }

    @Test func silenceHasNoAttackToKeep() {
        let format = AudioAssembly.format
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000)!
        buffer.frameLength = 48_000
        #expect(SampleMaker.trimLeadingSilence(buffer) == nil)
    }

    @Test func aLoopIsCutToWholeBars() throws {
        // 120 BPM: a bar is 2 s, so 3.7 s of audio keeps one bar.
        let buffer = delayedBurst(silence: 0, total: 3.7)
        let barFrames = Int(4 * 60 / 120.0 * AudioAssembly.format.sampleRate)
        // Asking for two bars of 3.7 s keeps the one whole bar that fits.
        let cut = SampleMaker.cutToWholeBars(buffer, barFrames: barFrames, bars: 2)
        let seconds = Double(cut.frameLength) / AudioAssembly.format.sampleRate
        #expect(abs(seconds - 2) < 0.01, "one whole bar fits in 3.7 s, got \(seconds)")
        let oneBar = SampleMaker.cutToWholeBars(buffer, barFrames: barFrames, bars: 1)
        let barSeconds = Double(oneBar.frameLength) / AudioAssembly.format.sampleRate
        #expect(abs(barSeconds - 2) < 0.01, "one bar is 2 s, got \(barSeconds)")
    }

    @Test func aLoopComesBackSeamless() {
        let buffer = delayedBurst(silence: 0, total: 4)
        let prepared = SampleMaker.prepare(buffer, kind: .loop, bpm: 120, bars: 2)
        let seconds = Double(prepared.frameLength) / AudioAssembly.format.sampleRate
        // 4 s cut to two bars (4 s) then folded by 30 ms.
        #expect(abs(seconds - (4 - SampleMaker.loopCrossfade)) < 0.05, "got \(seconds) s")
    }

    @Test func aTextureIsLeftAlone() {
        let buffer = delayedBurst()
        let prepared = SampleMaker.prepare(buffer, kind: .texture, bpm: 120, bars: 2)
        #expect(prepared.frameLength == buffer.frameLength)
    }

    @Test func askedLengthFollowsTheKind() {
        #expect(SampleMaker.seconds(kind: .oneShot, bpm: 120, bars: 1) == 2)
        #expect(abs(SampleMaker.seconds(kind: .loop, bpm: 120, bars: 2) - 4) < 0.001)
        #expect(SampleMaker.seconds(kind: .loop, bpm: 0, bars: 1) > 0)
    }
}

@Suite("Waveform")
struct WaveformTests {
    @Test func peaksFollowTheEnvelope() {
        let buffer = tone(0.5, amplitude: 0.8)
        let peaks = Waveform.peaks(buffer, count: 40)
        #expect(peaks.count == 40)
        #expect(peaks.max() ?? 0 > 0.7)
        #expect(peaks.min() ?? 1 < 0.85)
    }

    @Test func silenceHasFlatPeaks() {
        let peaks = Waveform.peaks(tone(0.2, amplitude: 0), count: 10)
        #expect(peaks.count == 10)
        #expect(peaks.allSatisfy { $0 == 0 })
    }

    @Test func askingForNoPeaksReturnsNothing() {
        #expect(Waveform.peaks(tone(0.1), count: 0).isEmpty)
    }
}

@Suite("Key detection")
struct KeyDetectionTests {
    /// A chord tone repeated, which is enough for the profile to see a tonic.
    private func triad(_ root: Double) -> AVAudioPCMBuffer {
        let format = AudioAssembly.format
        let frames = AVAudioFrameCount(2 * format.sampleRate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for channel in 0..<2 {
            let samples = buffer.floatChannelData![channel]
            for frame in 0..<Int(frames) {
                let time = Double(frame) / format.sampleRate
                var value = 0.0
                for interval in [0.0, 4.0, 7.0] {
                    let frequency = root * pow(2, interval / 12)
                    value += sin(2 * .pi * frequency * time)
                }
                samples[frame] = 0.2 * Float(value)
            }
        }
        return buffer
    }

    @Test func anATriadIsHeardAsA() throws {
        // A3 is 220 Hz; the profiles only need the pitch classes, not the octave.
        let key = try #require(KeyDetection.detect(triad(220)))
        #expect(key.name.hasSuffix("A") || key.name.hasPrefix("A"))
    }

    @Test func silenceHasNoKey() {
        #expect(KeyDetection.detect(tone(1, amplitude: 0)) == nil)
    }
}

@Suite("Channel strip")
struct ChannelStripTests {
    private func loudest(_ buffer: AVAudioPCMBuffer) -> Float {
        let samples = buffer.floatChannelData![0]
        return (0..<Int(buffer.frameLength)).map { abs(samples[$0]) }.max() ?? 0
    }

    @Test func everyEffectIsOffInAFreshStrip() {
        #expect(ChannelEffects().isBypassed)
        var effects = ChannelEffects()
        effects.chorus = 0.5
        #expect(!effects.isBypassed)
    }

    @Test func bitcrushSquaresTheSignalOff() {
        let buffer = tone(0.1, amplitude: 0.4)
        let before = buffer.floatChannelData![0][100]
        Mixdown.apply(effects: ChannelEffects(bitcrush: 4), to: buffer)
        let after = buffer.floatChannelData![0][100]
        #expect(after != before)
        // Four steps means every sample sits on a multiple of a quarter.
        #expect(abs(after * 4 - (after * 4).rounded()) < 0.001)
    }

    @Test func theCompressorPullsThePeakDown() {
        let buffer = tone(0.2, amplitude: 0.9)
        let before = loudest(buffer)
        Mixdown.apply(effects: ChannelEffects(threshold: -20, ratio: 4), to: buffer)
        #expect(loudest(buffer) < before)
    }

    @Test func aHighCutRemovesTheToneItSitsBelow() {
        let buffer = tone(0.2, frequency: 4000, amplitude: 0.5)
        Mixdown.apply(effects: ChannelEffects(highCutHz: 200), to: buffer)
        // The body of the tone is gone once the shelf has settled.
        let samples = buffer.floatChannelData![0]
        let tail =
            (Int(AudioAssembly.format.sampleRate * 0.1)..<Int(buffer.frameLength))
            .map { abs(samples[$0]) }.max() ?? 1
        #expect(tail < 0.05)
    }

    @Test func aMutedClipStaysOutOfTheMix() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "mge-mute-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try AudioAssembly.write(tone(1, amplitude: 0.5), to: directory.appending(path: "a.wav"))

        let arrangement = Arrangement(lanes: [
            Lane(name: "A", clips: [Clip(file: "a.wav", length: 1, muted: true)]),
            Lane(name: "B", clips: [Clip(file: "a.wav", length: 1)]),
        ])
        let mix = try Mixdown.render(arrangement) { directory.appending(path: $0) }
        // Only lane B is heard, so the sum is one tone, not two.
        let peak =
            (0..<Int(mix.frameLength))
            .map { abs(mix.floatChannelData![0][$0]) }.max() ?? 0
        #expect(peak < 0.55)
    }

    @Test func erasingARangeClosesTheGapOnEveryLane() {
        var arrangement = Arrangement(lanes: [
            // A clip crossing the whole range keeps both outer parts.
            Lane(name: "A", clips: [Clip(file: "a.wav", start: 0, length: 10)]),
            // One inside the range goes entirely; one after it moves left by the range's length.
            Lane(
                name: "B",
                clips: [
                    Clip(file: "b.wav", start: 3, length: 2),
                    Clip(file: "c.wav", start: 8, length: 2),
                ]),
        ])
        arrangement.erasing(2...6)

        let a = arrangement.lanes[0].clips
        #expect(a.count == 2)
        #expect(a[0].start == 0 && a[0].length == 2)
        // The tail starts where the head ended, and reads the source from past the erased part.
        #expect(a[1].start == 2 && a[1].length == 4 && a[1].offset == 6)

        let b = arrangement.lanes[1].clips
        #expect(b.count == 1)
        #expect(b[0].file == "c.wav" && b[0].start == 4 && b[0].length == 2)
        #expect(arrangement.duration == 6)
        // A range that is not a range changes nothing.
        var untouched = arrangement
        untouched.erasing(5...5)
        #expect(untouched.lanes.map(\.clips.count) == [2, 1])
    }

    @Test func masterGainScalesTheWholeMixAndTheLimiterKeepsItWhole() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "mge-master-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try AudioAssembly.write(tone(1, amplitude: 0.5), to: directory.appending(path: "a.wav"))

        func peak(gain: Double, limiter: Bool) throws -> Float {
            var arrangement = Arrangement(lanes: [
                Lane(name: "A", clips: [Clip(file: "a.wav", length: 1)])
            ])
            arrangement.masterGain = gain
            arrangement.limiter = limiter
            let mix = try Mixdown.render(arrangement) { directory.appending(path: $0) }
            return (0..<Int(mix.frameLength))
                .map { abs(mix.floatChannelData![0][$0]) }.max() ?? 0
        }

        let half = try peak(gain: 0.5, limiter: true)
        let full = try peak(gain: 1, limiter: true)
        #expect(abs(Double(half / full) - 0.5) < 0.02)
        // Pushed past full scale, the limiter holds it inside ±1 rather than clipping the top off.
        let loud = try peak(gain: 1.5, limiter: true)
        #expect(loud <= 1)
        #expect(loud > full)
        // An old project has no master keys and still opens at unity with the limiter on.
        let old = try JSONDecoder().decode(Arrangement.self, from: Data("{}".utf8))
        #expect(old.masterGain == 1 && old.limiter)
    }
}

/// Naming a song from its own words.
@Test func titleSuggesterNamesTheSong() {
    // The chorus that comes back wins, and the section labels never become a name.
    let lyrics = """
        [Verse]
        Snow on the window
        A quiet street

        [Chorus]
        Christmas lights are calling me home
        Christmas lights are calling me home
        """
    #expect(
        TitleSuggester.suggest(lyrics: lyrics, prompt: "warm pop")
            == "Christmas lights are calling me home")
    #expect(
        TitleSuggester.suggest(lyrics: "", prompt: "lofi piano for a rainy afternoon")
            == "lofi piano for a")
    #expect(
        TitleSuggester.suggest(lyrics: "[Intro]\n\n[Verse]", prompt: "", fallback: "Untitled")
            == "Untitled")
    #expect(
        TitleSuggester.shorten("one two three four five six seven eight")
            == "one two three four five six")
}

/// A bulk rename only touches the songs that change, and hands back what it replaced.
@Test func bulkTitlesLeaveTheUntouchedSongsAlone() {
    let silent = Project(title: "Untitled", prompt: "warm pop")
    let spoken = Project(title: "Untitled", lyrics: "[Chorus]\nhold the line\nhold the line")
    let named = Project(title: "hold the line", lyrics: "[Chorus]\nhold the line\nhold the line")
    let renames = TitleSuggester.renames([silent, spoken, named])
    // The one with words gets them; the one already named after them is left out.
    #expect(renames.new[spoken.id] == "hold the line")
    #expect(renames.new[named.id] == nil)
    // A song with no words falls back to its prompt, so it is renamed too.
    #expect(renames.new[silent.id] == "warm pop")
    #expect(renames.old[spoken.id] == "Untitled")
    #expect(renames.old[silent.id] == "Untitled")
}

/// Reading a long library a page at a time.
@Test func libraryPagesClampToWhatExists() {
    let items = Array(0..<95)
    #expect(LibraryQuery.pageCount(items.count, size: 40) == 3)
    #expect(LibraryQuery.page(items, page: 0, size: 40) == Array(0..<40))
    #expect(LibraryQuery.page(items, page: 2, size: 40) == Array(80..<95))
    // A page past the end falls back to the last one instead of showing nothing.
    #expect(LibraryQuery.page(items, page: 9, size: 40) == Array(80..<95))
    #expect(LibraryQuery.page(items, page: -1, size: 40) == Array(0..<40))
    #expect(LibraryQuery.page([Int](), page: 0, size: 40).isEmpty)
    #expect(LibraryQuery.pageCount(0, size: 40) == 1)
}

/// A LoRA set keeps its recordings and its trigger word, and stays out of the way of the rest.
@Test func loraSetGathersRecordingsAndSurvivesTheOriginals() throws {
    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appending(path: "lora-test-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = LoraStore(root: root)
    let source = root.appending(path: "take.wav")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data([0, 1, 2, 3]).write(to: source)

    var dataset = LoraDataset(name: "Night pad", trigger: "npad")
    dataset.files.append(try store.add(source, to: dataset))
    try store.save(dataset)
    // The set reads back with its recording even after the original is gone.
    try FileManager.default.removeItem(at: source)

    let loaded = store.list()
    #expect(loaded.count == 1)
    #expect(loaded.first?.name == "Night pad")
    #expect(loaded.first?.trigger == "npad")
    let file = loaded.first?.files.first.map { store.folder(for: dataset).appending(path: $0) }
    #expect(file.map { FileManager.default.fileExists(atPath: $0.path) } == true)

    try store.delete(dataset)
    #expect(store.list().isEmpty)
}

/// A key names its tonic and scale, and hands the model the key with the same notes.
@Test func keyScaleSpeaksTheModelsVocabulary() {
    let dorian = KeyScale.parse("D dorian")
    #expect(dorian?.tonic == 2)
    #expect(dorian?.engineKey == "C major")
    #expect(dorian?.text == "D dorian")
    // A plain key is not spelled out twice in the prompt.
    #expect(KeyScale.parse("A minor")?.caption == "A minor")
    #expect(KeyScale.parse("A minor")?.engineKey == "A minor")
    // A mode is explained once, because the model has no name for it.
    #expect(dorian?.caption == "D dorian, C major to the model")
    #expect(KeyScale.parse("H dorian") == nil)
    #expect(KeyScale.parse(nil) == nil)
    #expect(KeyScale(tonic: 14, mode: KeyScale.modes[0]).text == "D major")
}

/// A tag list becomes pills; a sentence stays a sentence, because cutting prose into pills is noise.
@Test func styleTagsSplitOnlyARealTagList() {
    let tags = StyleTags.tags(from: "warm piano, brushed drums , upright bass")
    #expect(tags == ["warm piano", "brushed drums", "upright bass"])
    // One phrase with a comma is still one phrase, and a very long piece is not a tag.
    #expect(StyleTags.tags(from: "a slow song, sung quietly").count == 2)
    #expect(StyleTags.tags(from: "one idea only").isEmpty)
    #expect(StyleTags.tags(from: String(repeating: "x", count: 41) + ", b").isEmpty)
    let many = StyleTags.pills(from: "a, b, c, d, e, f", max: 4)
    #expect(many.shown == ["a", "b", "c", "d"])
    #expect(many.hidden == 2)
    let few = StyleTags.pills(from: "a, b", max: 4)
    #expect(few.shown == ["a", "b"])
    #expect(few.hidden == 0)
}

/// A tag list in another script gets the quiet English line; an accented Latin tag and a
/// described sentence in Japanese do not, so the line never nags about ordinary prose.
@Test func aTagListInAnotherScriptGetsTheEnglishLine() {
    #expect(StyleTags.hasNonLatinTag("piano, скрипка"))
    #expect(StyleTags.hasNonLatinTag("ピアノ, 静か"))
    #expect(!StyleTags.hasNonLatinTag("piano, café, warm"))
    #expect(!StyleTags.hasNonLatinTag("クリスマスの楽曲"))
    #expect(!StyleTags.hasNonLatinTag(""))
}

/// Every text colour the app draws keeps the WCAG AAA ratio of 7:1 on its own background.
@Test func textColoursReachTheAaaContrastRatio() {
    for palette in [A11y.light, A11y.dark] {
        for ink in [palette.secondary, palette.accent, palette.warning, palette.star] {
            let ratio = A11y.contrast(ink, palette.background)
            #expect(ratio >= 7.0, "\(ink) on \(palette.background) is only \(ratio)")
        }
    }
    // The formula itself: black on white is the maximum, a colour against itself is the minimum.
    #expect(A11y.contrast("000000", "FFFFFF") > 20.9)
    #expect(abs(A11y.contrast("565656", "565656") - 1) < 0.001)
}

/// A take comparison opens on the newest takes, and the starred one is never dropped from it.
@Test func takeComparisonKeepsTheStarredTakeInView() {
    func take(_ seconds: Double, starred: Bool = false) -> Take {
        Take(
            id: UUID(), file: "take-\(seconds).wav", prompt: "", lyrics: "", seed: 1,
            seconds: seconds, createdAt: Date(timeIntervalSince1970: seconds), starred: starred)
    }
    let few = [take(1), take(2)]
    #expect(TakeCompare.selection(from: few).map(\.seconds) == [1, 2])
    let many = (1...6).map { take(Double($0)) }
    #expect(TakeCompare.selection(from: many).map(\.seconds) == [3, 4, 5, 6])
    // An old starred take still comes along, because that is the one being judged.
    let starredFirst = [take(1, starred: true)] + (2...6).map { take(Double($0)) }
    #expect(TakeCompare.selection(from: starredFirst).map(\.seconds) == [4, 5, 6, 1])
}

/// The quality step is the engine's own `--bits` choice, and an old project opens on the middle.
@Test func qualityStepIsTheEnginesBitsFlag() {
    #expect(Quality.draft.bits == 4)
    #expect(Quality.normal.bits == 8)
    #expect(Quality.final.bits == 16)
    let saved = try! JSONEncoder().encode(GenerationSettings(quality: .final))
    #expect(try! JSONDecoder().decode(GenerationSettings.self, from: saved).quality == .final)
    // A project written before the step existed still opens, on the usual balance.
    let old = Data(#"{"source":"text","backend":"aceMusicFlash","loop":false}"#.utf8)
    #expect(try! JSONDecoder().decode(GenerationSettings.self, from: old).quality == .normal)
}

/// The engine's own dials travel with the song, and an old project leaves them to the engine.
@Test func engineDialsAreOptionalAndRoundTrip() {
    let tuned = GenerationSettings(steps: 30, cfgScale: 3.5)
    let back = try! JSONDecoder().decode(
        GenerationSettings.self, from: try! JSONEncoder().encode(tuned))
    #expect(back.steps == 30)
    #expect(back.cfgScale == 3.5)
    // Untouched, they stay nil so the engine keeps the values it was evaluated with.
    let plain = try! JSONDecoder().decode(
        GenerationSettings.self, from: try! JSONEncoder().encode(GenerationSettings()))
    #expect(plain.steps == nil)
    #expect(plain.cfgScale == nil)
    let old = Data(#"{"source":"text","backend":"aceMusicFlash","loop":false}"#.utf8)
    let opened = try! JSONDecoder().decode(GenerationSettings.self, from: old)
    #expect(opened.steps == nil)
    #expect(opened.cfgScale == nil)
}

/// A MIDI file's parts are brought in by choice, and an empty choice keeps everything.
@Test func midiImportKeepsOnlyTheChosenParts() {
    let drums = Track(
        name: "Drums", program: 0, isDrum: true,
        notes: [
            Note(pitch: 36, start: 0, length: 120, velocity: 100)
        ])
    let melody = Track(
        name: "Melody", program: 0, isDrum: false,
        notes: [
            Note(pitch: 60, start: 0, length: 480, velocity: 90)
        ])
    let score = Score(tracks: [drums, melody])
    let only = score.restricted(to: [melody.id])
    #expect(only.tracks.map(\.name) == ["Melody"])
    #expect(only.noteCount == 1)
    // The tempo and PPQ survive, so the kept part lands on the same beat.
    #expect(only.ppq == score.ppq)
    #expect(only.tempoBPM == score.tempoBPM)
    #expect(score.restricted(to: []).tracks.isEmpty)
}

/// Keys played one at a time land on the grid and the cursor moves on by their length.
@Test func stepInputLaysNotesOnTheGrid() {
    let first = StepInput.note(pitch: 60, at: 500, length: 480, grid: 120)
    #expect(first.start == 480)
    #expect(first.length == 480)
    #expect(StepInput.nextCursor(after: first, grid: 120) == 960)

    // A short note still takes the next grid step, so the line keeps its rhythm.
    let short = StepInput.note(pitch: 62, at: 0, length: 30, grid: 120)
    #expect(short.length == 120)
    #expect(StepInput.nextCursor(after: short, grid: 120) == 120)

    // Pitches outside the MIDI range are clamped rather than written as invalid notes.
    #expect(StepInput.note(pitch: 200, at: 0, length: 480, grid: 480).pitch == 127)
    #expect(StepInput.note(pitch: -5, at: 0, length: 480, grid: 480).pitch == 0)
}

/// Bulk edits move only the chosen notes, keep them inside the MIDI range, and put copies after
/// the block rather than on top of it.
@Test func systemMetersReadTheMachineAndWarnWhenItIsTight() {
    let meters = SystemMeters.read(modelRoot: URL(fileURLWithPath: NSTemporaryDirectory()))
    #expect(meters.memoryUsed >= 0 && meters.memoryUsed <= 1)
    #expect(meters.memoryTotal > 0)
    #expect(meters.summary.hasPrefix("Memory "))
    // A missing disk figure is left out rather than shown as zero.
    #expect(!SystemMeters(memoryUsed: 0.2, memoryTotal: 16, diskFree: nil).summary.contains("·"))
    // Either edge warns; room on both does not.
    #expect(SystemMeters(memoryUsed: 0.95, memoryTotal: 16, diskFree: 50_000_000_000).isTight)
    #expect(SystemMeters(memoryUsed: 0.2, memoryTotal: 16, diskFree: 500_000_000).isTight)
    #expect(!SystemMeters(memoryUsed: 0.2, memoryTotal: 16, diskFree: 50_000_000_000).isTight)
}

/// One part written on its own keeps its notes where they were and leaves the rest out.
@Test func onePartWrittenAloneKeepsItsOwnNotes() throws {
    let bass = Track(
        name: "Bass", program: 33,
        notes: [
            Note(pitch: 40, start: 0, length: 480, velocity: 100),
            Note(pitch: 43, start: 480, length: 480, velocity: 100),
        ])
    let melody = Track(
        name: "Melody",
        notes: [
            Note(pitch: 72, start: 240, length: 240, velocity: 90)
        ])
    let score = Score(tempoBPM: 96, tracks: [bass, melody])

    let alone = try MidiFile.decode(MidiFile.encode(score.restricted(to: [bass.id])))
    #expect(alone.tracks.map(\.name) == ["Bass"])
    #expect(alone.noteCount == 2)
    #expect(alone.tempoBPM == 96)
    // The part lands on the same beats it had in the whole song.
    #expect(alone.tracks[0].notes.map(\.start) == [0, 480])
    #expect(alone.tracks[0].notes.map(\.pitch) == [40, 43])
}

@Test func arrangerTakesAreLetteredOnlyWhenThereIsMoreThanOne() {
    #expect(Arranger.variantName("Drums", index: 0, of: 1) == "Drums")
    #expect(Arranger.variantName("Drums", index: 0, of: 3) == "Drums A")
    #expect(Arranger.variantName("Drums", index: 2, of: 3) == "Drums C")
    // Out-of-range indexes stay a letter rather than crashing or producing nothing.
    #expect(Arranger.variantName("Drums", index: 99, of: 2) == "Drums Z")
}

@Test func aTempoWrittenInThePromptIsTheSongsTempo() {
    #expect(TempoText.bpm(in: "warm synth, 126 BPM") == 126)
    #expect(TempoText.bpm(in: "dusty piano, 82 bpm, soft brushes") == 82)
    #expect(TempoText.bpm(in: "126BPM lo-fi") == 126)
    #expect(TempoText.bpm(in: "slow 92.6 BPM ballad") == 93)
    // Only a real tempo counts: a year, a bar count or an impossible tempo is not one.
    #expect(TempoText.bpm(in: "recorded 2024, four bars") == nil)
    #expect(TempoText.bpm(in: "500 BPM") == nil)
    #expect(TempoText.bpm(in: "bpm") == nil)
    #expect(TempoText.bpm(in: "") == nil)
}

@Test func copiedNotesGoDownAtThePlayheadWithFreshIds() {
    let first = Note(pitch: 60, start: 240, length: 120)
    let second = Note(pitch: 64, start: 480, length: 240)
    let track = Track(name: "Melody", notes: [first, second])

    let taken = NoteSelection.copying(track, ids: [first.id, second.id])
    #expect(taken.map(\.pitch) == [60, 64])
    #expect(taken.first?.id == first.id)

    // Pasting puts the earliest copied note on the tick asked for, keeping the spacing between them.
    let (pasted, ids) = NoteSelection.pasting(taken, into: track, at: 960)
    #expect(pasted.notes.count == 4)
    let fresh = pasted.notes.filter { ids.contains($0.id) }
    #expect(fresh.count == 2)
    #expect(fresh.map(\.start).sorted() == [960, 1200])
    #expect(fresh.map(\.pitch).sorted() == [60, 64])
    // The notes already there are untouched.
    #expect(pasted.notes.contains { $0.id == first.id && $0.start == 240 })
    #expect(pasted.notes.contains { $0.id == second.id && $0.start == 480 })

    // Nothing lands before the start of the song, and an empty clipboard writes nothing.
    let (clamped, _) = NoteSelection.pasting(taken, into: track, at: -500)
    #expect(clamped.notes.count == 4)
    #expect(clamped.notes.map(\.start).min() == 0)
    let (untouched, none) = NoteSelection.pasting([], into: track, at: 480)
    #expect(none.isEmpty)
    #expect(untouched.notes.count == 2)
}

@Test func reusingASongKeepsTheBriefAndDropsTheTakes() {
    var source = Project(
        title: "Night drive", prompt: "warm synth, 100 bpm", lyrics: "[VerseA]\nhold on")
    source.settings.seconds = 42
    source.settings.quality = .final
    source.key = "A minor"
    source.sections = [SongSection(name: "VerseA", startBar: 1, bars: 8)]
    source.score.meter = "3/4"
    source.score.tempoBPM = 96
    source.score.tracks = [Track(name: "Melody", notes: [Note(pitch: 60, start: 0, length: 120)])]
    source.takes = [Take(file: "take-1.wav", prompt: source.prompt, seconds: 42)]

    let fresh = Project.reusing(source)
    #expect(fresh.id != source.id)
    #expect(fresh.title == "Night drive")
    #expect(fresh.prompt == source.prompt)
    #expect(fresh.lyrics == source.lyrics)
    #expect(fresh.settings.seconds == 42)
    #expect(fresh.settings.quality == .final)
    #expect(fresh.key == "A minor")
    #expect(fresh.sections == source.sections)
    #expect(fresh.score.meter == "3/4")
    #expect(fresh.score.tempoBPM == 96)
    // A clean sheet: nothing to listen to and nothing to edit yet.
    #expect(fresh.takes.isEmpty)
    #expect(fresh.score.tracks.isEmpty)
    #expect(fresh.audioFile == nil)
}

@Test func bulkEditsTouchOnlyTheChosenNotes() {
    let a = Note(pitch: 60, start: 10, length: 100)
    let b = Note(pitch: 64, start: 230, length: 100)
    let c = Note(pitch: 126, start: 400, length: 100)
    let track = Track(name: "Melody", notes: [a, b, c])
    let ids: Set<UUID> = [a.id, b.id]

    let up = NoteSelection.transpose(track, ids: ids, semitones: 2)
    #expect(up.notes[0].pitch == 62)
    #expect(up.notes[1].pitch == 66)
    #expect(up.notes[2].pitch == 126)

    // A note that would leave the range stays where it was.
    let tooHigh = NoteSelection.transpose(track, ids: [c.id], semitones: 5)
    #expect(tooHigh.notes[2].pitch == 126)

    let quantized = NoteSelection.quantize(track, ids: ids, grid: 120)
    #expect(quantized.notes[0].start == 0)
    #expect(quantized.notes[1].start == 240)
    #expect(quantized.notes[2].start == 400)

    let resized = NoteSelection.setLength(track, ids: ids, ticks: 0)
    #expect(resized.notes[0].length == 1)
    #expect(resized.notes[2].length == 100)

    // Velocity stays inside MIDI's 1...127 (zero would be a note-off) and leaves the rest alone.
    let louder = NoteSelection.setVelocity(track, ids: ids, velocity: 200)
    #expect(louder.notes[0].velocity == 127)
    #expect(louder.notes[1].velocity == 127)
    #expect(louder.notes[2].velocity == 96)
    #expect(NoteSelection.setVelocity(track, ids: ids, velocity: 0).notes[0].velocity == 1)

    let (copied, fresh) = NoteSelection.duplicate(track, ids: ids)
    #expect(copied.notes.count == 5)
    #expect(fresh.count == 2)
    // The copy starts where the block ended (330), not where the note was.
    let appended = copied.notes.suffix(2).map(\.start).sorted()
    #expect(appended == [330, 550])

    let gone = NoteSelection.removing(track, ids: ids)
    #expect(gone.notes.map(\.id) == [c.id])
}

/// An imported file moved by octaves keeps every note inside the MIDI range, and the tempo it is
/// read at is clamped rather than passed on as an impossible value.
@Test func octaveMoveAndTempoStayInRange() {
    let score = Score(
        ppq: 480, tempoBPM: 120,
        tracks: [
            Track(name: "Vocal", notes: [Note(pitch: 60, start: 0, length: 480)]),
            Track(name: "Top", notes: [Note(pitch: 120, start: 0, length: 480)]),
        ])

    let down = score.movedByOctaves(-1)
    #expect(down.tracks[0].notes[0].pitch == 48)
    #expect(down.tracks[1].notes[0].pitch == 108)
    // The notes are kept at the edge of the range instead of being dropped.
    #expect(score.movedByOctaves(2).tracks[1].notes[0].pitch == 127)
    #expect(score.movedByOctaves(0).tracks[0].notes[0].pitch == 60)

    #expect(score.withTempo(90).tempoBPM == 90)
    #expect(score.withTempo(1).tempoBPM == 20)
    #expect(score.withTempo(9000).tempoBPM == 400)
}

/// The words are laid under the melody: a line with more syllables than notes is marked, and the
/// notes are split between the lines of a block instead of all landing on the first one.
@Test func lyricsLandOnTheVocalNotesAndMarkTheShortLines() {
    #expect(LyricsMap.syllables(inLine: "Hold the line") == ["Hold", "the", "line"])
    #expect(LyricsMap.syllables(inLine: "little") == ["lit-", "tle"])
    // A script whose syllables are not letters is left whole rather than guessed at.
    #expect(LyricsMap.syllables(inLine: "こんにちは") == ["こんにちは"])

    let notes = (0..<8).map { Note(pitch: 60 + $0, start: $0 * 240, length: 240) }
    let score = Score(ppq: 480, tempoBPM: 120, tracks: [Track(name: "Vocal", notes: notes)])

    let lines = LyricsMap.lines(
        score: score,
        lyrics: "[Verse]\nla la la la\nna na na na",
        sections: [SongSection(name: "Verse", startBar: 1, bars: 1)])
    #expect(lines.map(\.text) == ["la la la la", "na na na na"])
    // Four syllables each, and the eight notes are shared between them.
    #expect(lines.map(\.noteCount) == [4, 4])
    #expect(!lines[0].isShort && !lines[1].isShort)
    // Each line starts where its own notes do.
    #expect(lines[0].start == 0)
    #expect(lines[1].start == 4 * 240)

    // Six syllables on the same four notes leaves two with nowhere to go.
    let short = LyricsMap.lines(
        score: score, lyrics: "[Verse]\nla la la la la la\nna na na na",
        sections: [SongSection(name: "Verse", startBar: 1, bars: 1)])
    #expect(short[0].isShort)
}

/// The lyrics are matched to the sections by their tag, and a chorus written once is reused.
@Test func aChorusWrittenOnceIsSungAgain() {
    let notes = (0..<16).map { Note(pitch: 60, start: $0 * 240, length: 240) }
    let score = Score(ppq: 480, tempoBPM: 120, tracks: [Track(name: "Vocal", notes: notes)])
    let sections = [
        SongSection(name: "Verse", startBar: 1, bars: 1),
        SongSection(name: "Chorus", startBar: 2, bars: 1),
        SongSection(name: "Chorus", startBar: 3, bars: 1),
    ]
    let lines = LyricsMap.lines(
        score: score, lyrics: "[Verse]\nla la\n[Chorus]\nna na na na", sections: sections)
    #expect(lines.count == 3)
    #expect(lines.filter { $0.text == "na na na na" }.count == 2)
}

/// The status row counts bars and beats from one, keeps a sixteenth readable, and names the pitch.
@Test func rollReadoutCountsBarsAndBeatsFromOne() {
    let ppq = 480
    #expect(RollReadout.describe(tick: 0, pitch: 60, ppq: ppq) == "bar 1 · beat 1 · C4")
    // A beat and a half into bar 2 is beat 2.5, not beat 1.5 of bar 3.
    #expect(
        RollReadout.describe(tick: 4 * ppq + ppq / 2, pitch: 69, ppq: ppq)
            == "bar 2 · beat 1.5 · A4")
    // A sixteenth keeps its place, and the last beat of a bar stays inside that bar.
    #expect(
        RollReadout.describe(tick: 7 * ppq + ppq / 4, pitch: 72, ppq: ppq)
            == "bar 2 · beat 4.25 · C5")
    // A negative or out-of-range value still reads something sane.
    #expect(RollReadout.describe(tick: -10, pitch: 200, ppq: ppq) == "bar 1 · beat 1 · G9")
}

/// A song in 3/4 keeps three beats to the bar in its ABC, its bar count and its bar lengths, and
/// a project saved before the meter existed still opens as 4/4.
@Test func meterSetsTheBarEverywhere() throws {
    let notes = [Note(pitch: 60, start: 0, length: 480, velocity: 100)]
    let threeFour = Score(
        ppq: 480, tempoBPM: 120,
        tracks: [Track(name: "Melody", program: 0, isDrum: false, notes: notes)],
        meter: "3/4")
    #expect(threeFour.beatsPerBar == 3)
    #expect(threeFour.barTicks == 1440)
    #expect(AbcWriter.encode(threeFour).contains("M:3/4"))
    #expect(AbcWriter.encode(threeFour).contains("M:4/4") == false)
    #expect(
        RollReadout.describe(tick: 1440, pitch: 60, ppq: 480, beatsPerBar: 3)
            == "bar 2 · beat 1 · C4")

    // Eight bars of 3/4 is three quarters the length of eight bars of 4/4 at the same tempo.
    var settings = GenerationSettings(source: .text)
    settings.bars = 8
    #expect(settings.duration(tempo: 120, beatsPerBar: 3) == 12)
    #expect(settings.duration(tempo: 120) == 16)

    // An old project has no meter key and reads as 4/4.
    let json = #"{"ppq":480,"tempoBPM":120,"tracks":[]}"#
    let old = try JSONDecoder().decode(Score.self, from: Data(json.utf8))
    #expect(old.meter == "4/4")
    #expect(old.beatsPerBar == 4)
}

/// Another song's notes come in at this song's tempo and meter, so a borrowed melody lines up with
/// the audio already rendered here instead of moving to the other song's bars.
@Test func anotherSongsNotesKeepThisSongsTempoAndMeter() {
    let here = Score(ppq: 480, tempoBPM: 135, tracks: [], meter: "3/4")
    let there = Score(
        ppq: 960, tempoBPM: 90,
        tracks: [
            Track(
                name: "Melody", notes: [Note(pitch: 64, start: 0, length: 480, velocity: 100)])
        ], meter: "4/4", chords: [1: "Am"])
    let adopted = here.adoptingNotes(of: there)
    #expect(adopted.tempoBPM == 135)
    #expect(adopted.meter == "3/4")
    #expect(adopted.tracks.map(\.name) == ["Melody"])
    #expect(adopted.chords == [1: "Am"])
    #expect(adopted.ppq == 960)
}

/// The computer keyboard plays the piano row: `a` is the base pitch, `k` its octave, and any
/// other key is left to the editor.
@Test func keyboardRowWritesThePianoNotes() {
    #expect(StepInput.keyPitch(for: "a", base: 60) == 60)
    #expect(StepInput.keyPitch(for: "w", base: 60) == 61)
    #expect(StepInput.keyPitch(for: "k", base: 60) == 72)
    #expect(StepInput.keyPitch(for: "K", base: 60) == 72)
    #expect(StepInput.keyPitch(for: "z", base: 60) == nil)
    #expect(StepInput.keyPitch(for: "a", base: 130) == 127)
}

/// The letter keys the grid answers to, and the cheat sheet that lists them.
@Test func editorLettersPickTheToolsAndQuantize() {
    #expect(EditorCommand.command(for: "v") == .select)
    #expect(EditorCommand.command(for: "B") == .draw)
    #expect(EditorCommand.command(for: "q") == .quantize)
    #expect(EditorCommand.command(for: "z") == nil)
    // Every command in the sheet has a key, and the letter commands agree with their key.
    for command in EditorCommand.allCases {
        #expect(!command.key.isEmpty)
        let letter = command.key.lowercased().first.map { EditorCommand.command(for: $0) }
        if command.key.count == 1 { #expect(letter == command) }
        #expect(!command.label.isEmpty)
        #expect(!command.label.contains("all") || command.label == "Select all")
    }
}

/// A lyric sheet keeps only its `[Section]` blocks, so model chatter never becomes lyrics.
@Test func lyricsSheetKeepsOnlyItsSections() {
    let reply = """
        Sure! Here is the song.
        [Verse]
        Hold the line tonight
        we are running out of time
        [Chorus]
        Sing it back to me

        """
    let sheet = PromptAssistant.parseLyrics(reply)
    #expect(sheet.hasPrefix("[Verse]"))
    #expect(sheet.contains("[Chorus]"))
    #expect(!sheet.contains("Sure!"))
    #expect(!sheet.hasSuffix("\n"))
    // Nothing but chatter is not a lyric sheet.
    #expect(PromptAssistant.parseLyrics("I cannot do that.").isEmpty)
}

/// A clip taken off the timeline comes back on its own lane, and one whose lane is gone stays in
/// the trash instead of landing somewhere else.
@Test func deletedClipsComeBackWhereTheyWere() {
    let lane = Lane(name: "Drums")
    let gone = Lane(name: "Gone")
    let clip = Clip(file: "kick.wav", start: 4, length: 2)
    var arrangement = Arrangement(lanes: [lane, gone])
    var trash = ClipTrash()
    trash.take(clip, from: lane.id)
    trash.take(Clip(file: "orphan.wav"), from: gone.id)
    arrangement.lanes.removeAll { $0.id == gone.id }
    #expect(trash.count == 2)

    trash.restore(into: &arrangement)
    #expect(arrangement.lanes[0].clips.map(\.file) == ["kick.wav"])
    #expect(arrangement.lanes[0].clips[0].start == 4)
    #expect(trash.count == 1)
    #expect(trash.items[0].clip.file == "orphan.wav")
}

/// A wordless score is played instead of sung over: the vocal part goes silent and the words
/// already in the project are what decides whether that happens.
@Test func wordlessScoreSilencesTheVocalPart() {
    let vocal = Track(name: "Vocal", program: 54, notes: [Note(pitch: 60, start: 0, length: 480)])
    let keys = Track(name: "Keys", program: 0, notes: [Note(pitch: 48, start: 0, length: 960)])
    let score = Score(tracks: [vocal, keys])
    #expect(score.vocalTrack?.name == "Vocal")

    let played = score.silencingVocal()
    #expect(played.tracks.first { $0.name == "Vocal" }?.notes.isEmpty == true)
    #expect(played.tracks.first { $0.name == "Keys" }?.notes.count == 1)
    #expect(played.noteCount == 1)
    // A score with no voice comes back untouched.
    let instrumental = Score(tracks: [keys])
    #expect(instrumental.silencingVocal().noteCount == instrumental.noteCount)

    #expect(NotesDrift.comparedLines("").isEmpty)
    #expect(!NotesDrift.comparedLines("la la\nla").isEmpty)
}

/// The take is heard while it is made: only the frames added since the last look are handed
/// out, and a half-written frame waits for its other half.
@Test func liveTakeHandsOutOnlyTheFramesThatAppeared() throws {
    let directory = FileManager.default.temporaryDirectory.appending(
        path: "live-take-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let session = directory.appending(path: "session")
    try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
    let pcm = session.appending(path: "audio.f32")

    var take = LiveTake()
    // Nothing written yet: nothing to hear.
    try Data().write(to: pcm)
    #expect(take.next(in: pcm).isEmpty)

    // Three frames, then a fourth cut in half: three are handed out, the half stays.
    var samples = (0..<7).map { Float($0) }
    var data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
    try data.write(to: pcm)
    #expect(take.next(in: pcm).count == 3 * LiveTake.bytesPerFrame)

    // The second look returns only the frame that was missing, not the three already played.
    samples = (0..<8).map { Float($0) }
    data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
    try data.write(to: pcm)
    #expect(take.next(in: pcm).count == 1 * LiveTake.bytesPerFrame)
    #expect(take.next(in: pcm).isEmpty)

    // The run's recording is found by its audio, not by any other folder.
    #expect(LiveTake.newestRecording(under: directory)?.lastPathComponent == "audio.f32")
    #expect(LiveTake.newestRecording(under: directory.appending(path: "nowhere")) == nil)
}

@Test func theNotesCardSaysWhereTheNotesCameFrom() {
    // A take of this song: numbered, and named when it has a name of its own.
    #expect(NotesFrom.take(n: 3).cardTitle.contains("3"))
    #expect(NotesFrom.take(n: 3, title: "Wind").cardTitle.contains("Wind"))
    #expect(NotesFrom.take(n: nil).cardTitle == Loc.t("Notes from a take"))
    #expect(NotesFrom.track(title: "Piano trio test").cardTitle.contains("Piano trio test"))
    #expect(NotesFrom.own.cardTitle == Loc.t("Your notes"))
    #expect(NotesFrom.ace.whereText == Loc.t("written by ACE Music"))

    // Every kind survives a round trip, and anything unreadable is the user's own notes rather
    // than an origin the card would be making up.
    let kinds: [NotesFrom] = [
        .own, .yue, .ace, .take(n: 2), .take(n: 4, title: "Wind"), .track(title: "Old song"),
    ]
    for kind in kinds {
        let saved = try! JSONEncoder().encode(kind)
        #expect(try! JSONDecoder().decode(NotesFrom.self, from: saved) == kind)
    }
    #expect(try! JSONDecoder().decode(NotesFrom.self, from: Data("{}".utf8)) == .own)
    #expect(
        try! JSONDecoder().decode(NotesFrom.self, from: Data(#"{"kind":"nonsense"}"#.utf8)) == .own)
    #expect(
        try! JSONDecoder().decode(
            NotesFrom.self, from: Data(#"{"kind":"track","title":"  "}"#.utf8))
            == .own)

    // The project keeps it, and a project saved before the field existed opens as no origin.
    var project = Project(title: "Night drive")
    project.notesFrom = .track(title: "Old song")
    let saved = try! JSONEncoder().encode(project)
    #expect(
        try! JSONDecoder().decode(Project.self, from: saved).notesFrom == .track(title: "Old song"))
    let old = try! JSONDecoder().decode(
        Project.self,
        from: Data(
            #"{"id":"\#(UUID().uuidString)","title":"Old","createdAt":0,"modifiedAt":0}"#.utf8))
    #expect(old.notesFrom == nil)
}
