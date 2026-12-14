import Foundation

/// One note event on a track. Times are in ticks of `Score.ppq`.
public struct Note: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var pitch: Int
    public var start: Int
    public var length: Int
    public var velocity: Int

    public init(id: UUID = UUID(), pitch: Int, start: Int, length: Int, velocity: Int = 96) {
        self.id = id
        self.pitch = pitch
        self.start = start
        self.length = length
        self.velocity = velocity
    }

    public var end: Int { start + length }
}

public struct Track: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    /// General MIDI program number, 0-based.
    public var program: Int
    public var isDrum: Bool
    public var notes: [Note]

    public init(
        id: UUID = UUID(), name: String, program: Int = 0, isDrum: Bool = false, notes: [Note] = []
    ) {
        self.id = id
        self.name = name
        self.program = program
        self.isDrum = isDrum
        self.notes = notes
    }

    /// Ticks past the last note end.
    public var extent: Int { notes.map(\.end).max() ?? 0 }
}

public struct Score: Codable, Hashable, Sendable {
    public var ppq: Int
    public var tempoBPM: Double
    public var tracks: [Track]
    /// The time signature, written "4/4" or "6/8". A project saved before it existed is in 4/4.
    public var meter: String
    /// The harmony, one symbol per bar keyed by the bar it starts on. A bar with no entry
    /// carries on the previous chord, the way a lead sheet reads.
    public var chords: [Int: String]

    public init(
        ppq: Int = 480, tempoBPM: Double = 120, tracks: [Track] = [],
        meter: String = "4/4", chords: [Int: String] = [:]
    ) {
        self.ppq = ppq
        self.tempoBPM = tempoBPM
        self.tracks = tracks
        self.meter = meter
        self.chords = chords
    }

    private enum CodingKeys: String, CodingKey {
        case ppq, tempoBPM, tracks, meter, chords
    }

    /// Chords arrived after the first projects were saved, so a missing key is an empty sheet;
    /// the meter is missing from those too, and a bar of four beats is what they were written in.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ppq = try container.decode(Int.self, forKey: .ppq)
        tempoBPM = try container.decode(Double.self, forKey: .tempoBPM)
        tracks = try container.decode([Track].self, forKey: .tracks)
        meter = try container.decodeIfPresent(String.self, forKey: .meter) ?? "4/4"
        chords = try container.decodeIfPresent([Int: String].self, forKey: .chords) ?? [:]
    }

    /// The same score with only the tracks named, for a MIDI file whose parts are not all wanted.
    public func restricted(to tracks: Set<UUID>) -> Score {
        var copy = self
        copy.tracks = self.tracks.filter { tracks.contains($0.id) }
        return copy
    }

    /// `other`'s notes and chords in this score's tempo and meter, for bringing another song's
    /// melody in: the audio here is already at this tempo, so its bars must not move.
    public func adoptingNotes(of other: Score) -> Score {
        var copy = other
        copy.tempoBPM = tempoBPM
        copy.meter = meter
        return copy
    }

    /// The chord sounding over `bar`: its own, or the nearest one before it.
    public func chord(atBar bar: Int) -> String? {
        chords[bar] ?? chords.keys.filter { $0 < bar }.max().flatMap { chords[$0] }
    }

    public var extent: Int { tracks.map(\.extent).max() ?? 0 }

    /// Lowest and highest sounding pitch, widened to a usable editing window.
    public var pitchRange: ClosedRange<Int> {
        let pitches = tracks.flatMap(\.notes).map(\.pitch)
        guard let low = pitches.min(), let high = pitches.max() else { return 48...72 }
        return max(0, low - 3)...min(127, high + 3)
    }

    public func seconds(forTicks ticks: Int) -> Double {
        Double(ticks) / Double(ppq) * 60.0 / tempoBPM
    }

    /// Beats in a bar, read from the meter: "6/8" is six, "3/4" is three, and a meter that
    /// cannot be read falls back to four so nothing divides by zero.
    public var beatsPerBar: Int {
        let beats = meter.split(separator: "/").first.flatMap { Int($0) } ?? 4
        return max(1, min(16, beats))
    }

    /// Ticks in a bar at this meter and resolution — what a bar means everywhere in the app.
    public var barTicks: Int { max(1, ppq * beatsPerBar) }

    /// The meters the picker offers: the common ones, plus the compound ones a groove is written in.
    public static let meters = ["4/4", "3/4", "2/4", "5/4", "7/8", "6/8", "12/8"]

    public func ticks(forSeconds seconds: Double) -> Int {
        Int((seconds * tempoBPM / 60.0 * Double(ppq)).rounded())
    }
}

/// One finished attempt at the same song. A song keeps its takes so two of them can be compared
/// and the best one kept, instead of throwing work away each time the model is asked again.
public struct Take: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    /// Audio file name inside the project bundle.
    public var file: String
    /// The prompt and lyrics as they were when this take was made.
    public var prompt: String
    public var lyrics: String
    public var seed: Int?
    public var seconds: Double
    public var createdAt: Date
    /// The take the song is keeping; the others stay for comparison.
    public var starred: Bool
    /// The engine session that wrote this take, relative to the bundle: what a retake redoes.
    public var session: String?

    public init(
        id: UUID = UUID(),
        file: String,
        prompt: String = "",
        lyrics: String = "",
        seed: Int? = nil,
        seconds: Double = 0,
        createdAt: Date = Date(),
        starred: Bool = false,
        session: String? = nil
    ) {
        self.id = id
        self.file = file
        self.prompt = prompt
        self.lyrics = lyrics
        self.seed = seed
        self.seconds = seconds
        self.createdAt = createdAt
        self.starred = starred
        self.session = session
    }

    private enum CodingKeys: String, CodingKey {
        case id, file, prompt, lyrics, seed, seconds, createdAt, starred, session
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        file = try values.decode(String.self, forKey: .file)
        prompt = try values.decodeIfPresent(String.self, forKey: .prompt) ?? ""
        lyrics = try values.decodeIfPresent(String.self, forKey: .lyrics) ?? ""
        seed = try values.decodeIfPresent(Int.self, forKey: .seed)
        seconds = try values.decodeIfPresent(Double.self, forKey: .seconds) ?? 0
        createdAt = try values.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        starred = try values.decodeIfPresent(Bool.self, forKey: .starred) ?? false
        session = try values.decodeIfPresent(String.self, forKey: .session)
    }
}

/// A named stretch of the song: intro, verse, chorus. It marks the form on the sheet and gives the
/// arranger a range to work on without counting bars by hand.
public struct SongSection: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    /// First bar, counting from 1.
    public var startBar: Int
    public var bars: Int

    public init(id: UUID = UUID(), name: String, startBar: Int, bars: Int = 4) {
        self.id = id
        self.name = name
        self.startBar = startBar
        self.bars = bars
    }

    public var endBar: Int { startBar + max(1, bars) - 1 }
    public var label: String { "\(name) · bars \(startBar)–\(endBar)" }

    private enum CodingKeys: String, CodingKey {
        case id, name, startBar, bars
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decodeIfPresent(String.self, forKey: .name) ?? "Section"
        startBar = try values.decodeIfPresent(Int.self, forKey: .startBar) ?? 1
        bars = try values.decodeIfPresent(Int.self, forKey: .bars) ?? 4
    }
}

/// The saved state of one song: the prompt that made it, the audio, and the editable score.
public struct Project: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var title: String
    public var prompt: String
    public var lyrics: String
    public var seed: Int?
    public var createdAt: Date
    public var modifiedAt: Date
    /// Audio file name inside the project bundle, when a generation finished.
    public var audioFile: String?
    /// True once MuScriptor has written `score`.
    public var transcribed: Bool
    public var score: Score
    public var notes: String
    /// How this song is made: from text, a picture, a recording or a MIDI score.
    public var settings: GenerationSettings
    /// The recording the audio source was made from, copied into the bundle.
    public var sourceAudio: String?
    /// Favourites, tags, collections and the trash.
    public var library: LibraryMetadata
    /// The multitrack arrangement the DAW edits and the mix is rendered from.
    public var arrangement: Arrangement
    /// Cover image inside the bundle, when one has been drawn or imported.
    public var coverFile: String?
    /// Every take of this song, oldest first; `audioFile` is the one being listened to.
    public var takes: [Take]
    /// The form of the song, as named stretches of bars.
    public var sections: [SongSection]
    /// The key the song is written in, as a name such as "A minor"; empty when unknown.
    public var key: String
    /// What the engine said when the last generation failed, kept until one finishes.
    public var lastError: String?
    /// Where the notes on the sheet came from: a take of this song, another song, the engine, or
    /// the user. Missing from older projects, which then read as the user's own.
    public var notesFrom: NotesFrom?

    public init(
        id: UUID = UUID(),
        title: String,
        prompt: String = "",
        lyrics: String = "",
        seed: Int? = nil,
        createdAt: Date = Date(),
        modifiedAt: Date = Date(),
        audioFile: String? = nil,
        transcribed: Bool = false,
        score: Score = Score(),
        notes: String = "",
        settings: GenerationSettings = GenerationSettings(),
        sourceAudio: String? = nil,
        library: LibraryMetadata = LibraryMetadata(),
        arrangement: Arrangement = Arrangement(),
        coverFile: String? = nil,
        takes: [Take] = [],
        sections: [SongSection] = [],
        key: String = "",
        lastError: String? = nil,
        notesFrom: NotesFrom? = nil
    ) {
        self.id = id
        self.title = title
        self.prompt = prompt
        self.lyrics = lyrics
        self.seed = seed
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.audioFile = audioFile
        self.transcribed = transcribed
        self.score = score
        self.notes = notes
        self.settings = settings
        self.sourceAudio = sourceAudio
        self.library = library
        self.arrangement = arrangement
        self.coverFile = coverFile
        self.takes = takes
        self.sections = sections
        self.key = key
        self.lastError = lastError
        self.notesFrom = notesFrom
    }

    /// A new song on the same brief: the settings, words, form, tempo and key come over, but no
    /// takes, notes or audio, so the same prompt can be tried again from a clean sheet.
    public static func reusing(_ source: Project) -> Project {
        var fresh = Project(title: source.title, prompt: source.prompt, lyrics: source.lyrics)
        fresh.settings = source.settings
        fresh.sections = source.sections
        fresh.key = source.key
        fresh.score.meter = source.score.meter
        fresh.score.tempoBPM = source.score.tempoBPM
        return fresh
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, prompt, lyrics, seed, createdAt, modifiedAt
        case audioFile, transcribed, score, notes, settings, sourceAudio
        case library, arrangement, coverFile, takes, sections, key, lastError
        case notesFrom
    }

    /// A project saved before `settings` and `sourceAudio` existed still opens.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
        prompt = try values.decodeIfPresent(String.self, forKey: .prompt) ?? ""
        lyrics = try values.decodeIfPresent(String.self, forKey: .lyrics) ?? ""
        seed = try values.decodeIfPresent(Int.self, forKey: .seed)
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        modifiedAt = try values.decode(Date.self, forKey: .modifiedAt)
        audioFile = try values.decodeIfPresent(String.self, forKey: .audioFile)
        transcribed = try values.decodeIfPresent(Bool.self, forKey: .transcribed) ?? false
        score = try values.decodeIfPresent(Score.self, forKey: .score) ?? Score()
        notes = try values.decodeIfPresent(String.self, forKey: .notes) ?? ""
        settings =
            try values.decodeIfPresent(GenerationSettings.self, forKey: .settings)
            ?? GenerationSettings()
        sourceAudio = try values.decodeIfPresent(String.self, forKey: .sourceAudio)
        library =
            try values.decodeIfPresent(LibraryMetadata.self, forKey: .library) ?? LibraryMetadata()
        arrangement =
            try values.decodeIfPresent(Arrangement.self, forKey: .arrangement) ?? Arrangement()
        coverFile = try values.decodeIfPresent(String.self, forKey: .coverFile)
        takes = try values.decodeIfPresent([Take].self, forKey: .takes) ?? []
        sections = try values.decodeIfPresent([SongSection].self, forKey: .sections) ?? []
        key = try values.decodeIfPresent(String.self, forKey: .key) ?? ""
        lastError = try values.decodeIfPresent(String.self, forKey: .lastError)
        notesFrom = try values.decodeIfPresent(NotesFrom.self, forKey: .notesFrom)
    }
}
