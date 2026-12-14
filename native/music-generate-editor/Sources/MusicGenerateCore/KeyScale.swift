import Foundation

/// The key a song is in: a tonic plus a scale.
///
/// Saved as "<tonic> <scale>" ("D dorian"), which is also what the model reads. The engine's own
/// vocabulary is major and minor only, so a mode is handed over as the major or minor key holding
/// the same notes — D dorian becomes C major, as the model has no mode names.
public struct KeyScale: Hashable, Sendable {
    public struct Mode: Hashable, Sendable {
        public let id: String
        /// Semitones above the tonic of the major or minor key holding the same notes.
        public let offset: Int
        public let isMinor: Bool

        /// The name put in the prompt.
        public var name: String {
            id == "major" || id == "minor" ? id : id.capitalized
        }
    }

    public static let tonics = ["C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]

    public static let modes: [Mode] = [
        Mode(id: "major", offset: 0, isMinor: false),
        Mode(id: "minor", offset: 0, isMinor: true),
        Mode(id: "dorian", offset: 10, isMinor: false),
        Mode(id: "phrygian", offset: 8, isMinor: false),
        Mode(id: "lydian", offset: 7, isMinor: false),
        Mode(id: "mixolydian", offset: 5, isMinor: false),
        Mode(id: "locrian", offset: 1, isMinor: false),
        Mode(id: "harmonic minor", offset: 0, isMinor: true),
        Mode(id: "melodic minor", offset: 0, isMinor: true),
        Mode(id: "major pentatonic", offset: 0, isMinor: false),
        Mode(id: "minor pentatonic", offset: 0, isMinor: true),
        Mode(id: "blues", offset: 0, isMinor: true),
        Mode(id: "phrygian dominant", offset: 5, isMinor: true),
        Mode(id: "double harmonic", offset: 0, isMinor: false),
        Mode(id: "hungarian minor", offset: 0, isMinor: true),
    ]

    /// Index into `tonics`.
    public var tonic: Int
    public var mode: Mode

    public init(tonic: Int, mode: Mode) {
        self.tonic = ((tonic % 12) + 12) % 12
        self.mode = mode
    }

    public var text: String { "\(Self.tonics[tonic]) \(mode.id)" }

    /// What the engine is told: a major or minor key on the tonic the notes share.
    public var engineKey: String {
        let root = (tonic + mode.offset) % 12
        return Self.tonics[root] + (mode.isMinor ? " minor" : " major")
    }

    /// "D dorian (C major to the model)" for a caption; plain keys name themselves once.
    public var caption: String {
        mode.offset == 0 && (mode.id == "major" || mode.id == "minor")
            ? text
            : "\(text), \(engineKey) to the model"
    }

    /// Reads "<tonic> <scale>"; anything else is no key at all.
    public static func parse(_ text: String?) -> KeyScale? {
        guard let text else { return nil }
        let parts = text.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2,
            let tonic = tonics.firstIndex(of: parts[0]),
            let mode = modes.first(where: { $0.id == parts[1].lowercased() })
        else { return nil }
        return KeyScale(tonic: tonic, mode: mode)
    }
}
