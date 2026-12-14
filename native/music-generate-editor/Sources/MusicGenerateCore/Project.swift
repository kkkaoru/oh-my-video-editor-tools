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

    public init(ppq: Int = 480, tempoBPM: Double = 120, tracks: [Track] = []) {
        self.ppq = ppq
        self.tempoBPM = tempoBPM
        self.tracks = tracks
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

    public func ticks(forSeconds seconds: Double) -> Int {
        Int((seconds * tempoBPM / 60.0 * Double(ppq)).rounded())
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
        sourceAudio: String? = nil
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
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, prompt, lyrics, seed, createdAt, modifiedAt
        case audioFile, transcribed, score, notes, settings, sourceAudio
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
    }
}
