import Foundation

/// Where the notes on the sheet came from: drawn here, written by an engine, taken from a take of
/// this song, or taken down from another song's melody.
///
/// A description that cannot be read (an older project, a hand-edited file) is the user's own, so
/// the card never claims an origin it does not know.
public enum NotesFrom: Codable, Hashable, Sendable {
    /// Drawn, played in, pasted from ABC or imported from a MIDI file.
    case own
    /// Written by YuE2's melody plan.
    case yue
    /// Written by ACE Music.
    case ace
    /// Transcribed from a take of this song; `n` is its row number, `title` its own name if it has one.
    case take(n: Int?, title: String? = nil)
    /// Taken down from another song.
    case track(title: String)

    private enum CodingKeys: String, CodingKey {
        case kind, n, title
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try values.decodeIfPresent(String.self, forKey: .kind) ?? ""
        switch kind {
        case "yue": self = .yue
        case "ace": self = .ace
        case "take":
            let name = try values.decodeIfPresent(String.self, forKey: .title)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            self = .take(
                n: try values.decodeIfPresent(Int.self, forKey: .n),
                title: (name?.isEmpty ?? true) ? nil : name)
        case "track":
            let name = try values.decodeIfPresent(String.self, forKey: .title)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            self = (name?.isEmpty ?? true) ? .own : .track(title: name ?? "")
        default: self = .own
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .own: try values.encode("own", forKey: .kind)
        case .yue: try values.encode("yue", forKey: .kind)
        case .ace: try values.encode("ace", forKey: .kind)
        case .take(let n, let title):
            try values.encode("take", forKey: .kind)
            try values.encodeIfPresent(n, forKey: .n)
            try values.encodeIfPresent(title, forKey: .title)
        case .track(let title):
            try values.encode("track", forKey: .kind)
            try values.encode(title, forKey: .title)
        }
    }

    /// The notes card's title: "Notes from take 3 “Wind”", "Your notes", "ACE Music's notes".
    public var cardTitle: String {
        switch self {
        case .own: return Loc.t("Your notes")
        case .yue: return Loc.t("YuE2's notes")
        case .ace: return Loc.t("ACE Music's notes")
        case .take(let n, let title):
            guard let n else { return Loc.t("Notes from a take") }
            guard let title else { return String(format: Loc.t("Notes from take %d"), n) }
            return String(format: Loc.t("Notes from take %d “%@”"), n, title)
        case .track(let title): return String(format: Loc.t("Notes from “%@”"), title)
        }
    }

    /// The short phrase the notes row carries after the count: "from take 3", "yours".
    public var whereText: String {
        switch self {
        case .own: return Loc.t("yours")
        case .yue: return Loc.t("written by YuE2")
        case .ace: return Loc.t("written by ACE Music")
        case .take(let n, _):
            guard let n else { return Loc.t("from a take") }
            return String(format: Loc.t("from take %d"), n)
        case .track(let title): return String(format: Loc.t("from “%@”"), title)
        }
    }
}
