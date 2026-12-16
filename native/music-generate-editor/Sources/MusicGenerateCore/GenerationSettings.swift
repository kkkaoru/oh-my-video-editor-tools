import Foundation

/// What the song is made from: a written prompt, a picture, a recording, or a MIDI score.
public enum GenerationSource: String, Codable, CaseIterable, Identifiable, Sendable {
    case text
    case image
    case audio
    case midi

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .text: Loc.t("Text")
        case .image: Loc.t("Image")
        case .audio: Loc.t("Audio")
        case .midi: Loc.t("MIDI score")
        }
    }

    public var detail: String {
        switch self {
        case .text: Loc.t("A prompt describes the song")
        case .image: Loc.t("The picture's colour and texture choose the mood")
        case .audio: Loc.t("The recording's level, brightness and tempo choose the mood")
        case .midi: Loc.t("ACE sings this score instead of writing one")
        }
    }
}

/// Where the new audio sits relative to the recording it was made from.
public enum Placement: String, Codable, CaseIterable, Identifiable, Sendable {
    case replace
    case before
    case after

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .replace: "Replace"
        case .before: "Before the recording"
        case .after: "After the recording"
        }
    }
}

/// How carefully the engine should run: the language model's weight width.
///
/// The engine takes `--bits 4|8|16`, and fewer bits make a song faster but a little rougher, so
/// the three steps are the same trade the engine itself offers rather than a guess of ours.
public enum Quality: String, Codable, CaseIterable, Identifiable, Sendable {
    case draft
    case normal
    case final

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .draft: Loc.t("Draft")
        case .normal: Loc.t("Normal")
        case .final: Loc.t("Final")
        }
    }

    public var detail: String {
        switch self {
        case .draft: Loc.t("4 bits: quickest, for trying ideas")
        case .normal: Loc.t("8 bits: the usual balance")
        case .final: Loc.t("16 bits: slowest, the cleanest result")
        }
    }

    /// The engine's `--bits` value.
    public var bits: Int {
        switch self {
        case .draft: 4
        case .normal: 8
        case .final: 16
        }
    }
}

/// How much of the score YuE2 plans before it writes the audio.
public enum YueCotMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case full
    case melody
    case off

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .full: Loc.t("Full score")
        case .melody: Loc.t("Melody only")
        case .off: Loc.t("No score")
        }
    }

    public var detail: String {
        switch self {
        case .full: Loc.t("Writes chords and melody first, then sings it")
        case .melody: Loc.t("Writes the melody first, without chord symbols")
        case .off: Loc.t("Skips the score and writes the audio straight away")
        }
    }
}

/// Which part Magenta RealTime 3 adds to the recording it is given.
public enum MagentaRole: String, Codable, CaseIterable, Identifiable, Sendable {
    case bass
    case drums
    case other

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .bass: Loc.t("Bass")
        case .drums: Loc.t("Drums")
        case .other: Loc.t("Other")
        }
    }
}

/// How the next generation should be made. Every field is editable in the song's inspector and
/// saved with the project, so reopening a song restores exactly how it was produced.
public struct GenerationSettings: Codable, Hashable, Sendable {
    public var source: GenerationSource
    /// Which local engine writes the audio.
    public var backend: GenerationBackend
    /// A file copied into the project bundle: `source.png`, `source.wav` or `source.mid`.
    public var inputFile: String?
    /// Requested length. `seconds` wins; otherwise `bars` at the song's tempo; nil lets ACE decide.
    public var seconds: Double?
    public var bars: Int?
    /// Fold the tail into the head so the result repeats without a seam.
    public var loop: Bool
    /// Generate this many pieces and stitch them, for a long song or a varied one.
    public var segments: Int
    /// Audio source only: where the new part goes.
    public var placement: Placement
    /// Audio source only: repeat the new part until it covers the recording, then place it.
    public var repeatToSource: Bool
    /// Crossfade used by the loop fold, the stitching and the join, in seconds.
    public var crossfade: Double
    /// How many takes to make in one go: 1, 2 or 4, so the best one can be picked.
    public var takes: Int
    /// Write the notes from the finished audio as soon as the song is done.
    public var transcribeAfter: Bool
    /// The key to write in, as "<tonic> <scale>"; nil lets the model choose.
    public var keyScale: String?
    /// How carefully the engine runs.
    public var quality: Quality
    /// The engine's own DiT step count; nil leaves the engine's evaluated default.
    public var steps: Int?
    /// The engine's guidance scale; nil leaves the engine's evaluated default (no guidance).
    public var cfgScale: Double?
    /// Hand the song's own score to the engine whatever the source is, so it sings these notes.
    public var singNotes: Bool
    /// How much of the score YuE2 plans first.
    public var yueCot: YueCotMode
    /// Which role Magenta RealTime 3 adds when it is given a recording.
    public var magentaRole: MagentaRole?

    public init(
        source: GenerationSource = .text,
        backend: GenerationBackend = .aceMusicFlash,
        inputFile: String? = nil,
        seconds: Double? = nil,
        bars: Int? = nil,
        loop: Bool = false,
        segments: Int = 1,
        placement: Placement = .replace,
        repeatToSource: Bool = false,
        crossfade: Double = 0.03,
        takes: Int = 1,
        transcribeAfter: Bool = true,
        keyScale: String? = nil,
        quality: Quality = .normal,
        steps: Int? = nil,
        cfgScale: Double? = nil,
        singNotes: Bool = false,
        yueCot: YueCotMode = .full,
        magentaRole: MagentaRole? = nil
    ) {
        self.source = source
        self.backend = backend
        self.inputFile = inputFile
        self.seconds = seconds
        self.bars = bars
        self.loop = loop
        self.segments = segments
        self.placement = placement
        self.repeatToSource = repeatToSource
        self.crossfade = crossfade
        self.takes = takes
        self.transcribeAfter = transcribeAfter
        self.keyScale = keyScale
        self.quality = quality
        self.steps = steps
        self.cfgScale = cfgScale
        self.singNotes = singNotes
        self.yueCot = yueCot
        self.magentaRole = magentaRole
    }

    /// The length in seconds for a score at `tempo`, so a bar count stays on the beat. `beatsPerBar`
    /// comes from the song's meter, so eight bars of 3/4 is three quarters of eight bars of 4/4.
    public func duration(tempo: Double, beatsPerBar: Int = 4) -> Double? {
        if let seconds { return max(0.5, min(600, seconds)) }
        if let bars {
            let beats = Double(max(1, min(16, beatsPerBar)))
            return max(0.5, min(600, Double(bars) * beats * 60 / max(1, tempo)))
        }
        return nil
    }

    private enum CodingKeys: String, CodingKey {
        case source, backend, inputFile, seconds, bars, loop, segments
        case placement, repeatToSource, crossfade, takes, transcribeAfter, keyScale, quality
        case steps, cfgScale, singNotes, yueCot, magentaRole
    }

    /// A project saved before backends were selectable still opens on ACE Music V1 Flash.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        source = try values.decodeIfPresent(GenerationSource.self, forKey: .source) ?? .text
        backend =
            try values.decodeIfPresent(GenerationBackend.self, forKey: .backend) ?? .aceMusicFlash
        inputFile = try values.decodeIfPresent(String.self, forKey: .inputFile)
        seconds = try values.decodeIfPresent(Double.self, forKey: .seconds)
        bars = try values.decodeIfPresent(Int.self, forKey: .bars)
        loop = try values.decodeIfPresent(Bool.self, forKey: .loop) ?? false
        segments = try values.decodeIfPresent(Int.self, forKey: .segments) ?? 1
        placement = try values.decodeIfPresent(Placement.self, forKey: .placement) ?? .replace
        repeatToSource = try values.decodeIfPresent(Bool.self, forKey: .repeatToSource) ?? false
        crossfade = try values.decodeIfPresent(Double.self, forKey: .crossfade) ?? 0.03
        takes = try values.decodeIfPresent(Int.self, forKey: .takes) ?? 1
        transcribeAfter = try values.decodeIfPresent(Bool.self, forKey: .transcribeAfter) ?? true
        keyScale = try values.decodeIfPresent(String.self, forKey: .keyScale)
        quality = try values.decodeIfPresent(Quality.self, forKey: .quality) ?? .normal
        steps = try values.decodeIfPresent(Int.self, forKey: .steps)
        cfgScale = try values.decodeIfPresent(Double.self, forKey: .cfgScale)
        singNotes = try values.decodeIfPresent(Bool.self, forKey: .singNotes) ?? false
        yueCot = try values.decodeIfPresent(YueCotMode.self, forKey: .yueCot) ?? .full
        magentaRole = try values.decodeIfPresent(MagentaRole.self, forKey: .magentaRole)
    }
}
