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
        case .text: "Text"
        case .image: "Image"
        case .audio: "Audio"
        case .midi: "MIDI score"
        }
    }

    public var detail: String {
        switch self {
        case .text: "A prompt describes the song"
        case .image: "The picture's colour and texture choose the mood"
        case .audio: "The recording's level, brightness and tempo choose the mood"
        case .midi: "ACE sings this score instead of writing one"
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

/// How the next generation should be made. Every field is editable in the song's inspector and
/// saved with the project, so reopening a song restores exactly how it was produced.
public struct GenerationSettings: Codable, Hashable, Sendable {
    public var source: GenerationSource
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

    public init(
        source: GenerationSource = .text,
        inputFile: String? = nil,
        seconds: Double? = nil,
        bars: Int? = nil,
        loop: Bool = false,
        segments: Int = 1,
        placement: Placement = .replace,
        repeatToSource: Bool = false,
        crossfade: Double = 0.03
    ) {
        self.source = source
        self.inputFile = inputFile
        self.seconds = seconds
        self.bars = bars
        self.loop = loop
        self.segments = segments
        self.placement = placement
        self.repeatToSource = repeatToSource
        self.crossfade = crossfade
    }

    /// The length in seconds for a score at `tempo`, so a bar count stays on the beat.
    public func duration(tempo: Double) -> Double? {
        if let seconds { return max(0.5, min(600, seconds)) }
        if let bars { return max(0.5, min(600, Double(bars) * 4 * 60 / max(1, tempo))) }
        return nil
    }
}
