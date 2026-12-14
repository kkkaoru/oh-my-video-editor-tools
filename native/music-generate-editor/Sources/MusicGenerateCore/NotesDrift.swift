import Foundation

/// Whether the notes still belong to the words and the style beside them, ported from remiqora's
/// `utils/notesDrift.ts`. A big change of the words alone is only said — the user decides; the words and
/// the style both changed means another song, so the notes are set aside.
public enum NotesDrift {
    /// The words and the style a decision compares.
    public struct Text: Equatable {
        public var lyrics: String
        public var style: String

        public init(lyrics: String, style: String) {
            self.lyrics = lyrics
            self.style = style
        }
    }

    /// `none`: the notes fit. `drift`: the words changed a lot (said, the user decides). `aside`: the
    /// words and the style both changed, so the notes belong to another song and are set aside.
    public enum Change: Equatable {
        case none
        case drift
        case aside
    }

    /// A text's sung lines as compared: no section tags, case, punctuation or spacing (none of it changes
    /// the syllables).
    public static func comparedLines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .filter { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return !trimmed.isEmpty && !(trimmed.hasPrefix("[") && trimmed.hasSuffix("]"))
            }
            .map { line in
                let bare = String(
                    String.UnicodeScalarView(
                        line.lowercased().unicodeScalars.filter {
                            !CharacterSet.punctuationCharacters.contains($0)
                                && !CharacterSet.symbols.contains($0)
                        }))
                return bare.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }
            .filter { !$0.isEmpty }
    }

    /// At least half the lines (and two or more) are not among the notes' words. Notes made before any
    /// words (drawn, imported, taken from a song) are waiting for words: writing them is no change.
    public static func lyricsDrifted(base: String, now: String) -> Bool {
        let known = Set(comparedLines(base))
        if known.isEmpty { return false }
        let lines = comparedLines(now)
        let fresh = lines.filter { !known.contains($0) }.count
        return fresh >= 2 && fresh * 2 >= lines.count
    }

    /// A style's words (tags or a caption), lowercased, two letters or more.
    public static func styleWords(_ text: String) -> Set<String> {
        let words = text.lowercased().split { !($0.isLetter || $0.isNumber) }
        return Set(words.filter { $0.count >= 2 }.map(String.init))
    }

    /// The style is another one: fewer than half of the words of both are shared (a tag added or dropped is
    /// no change). A style written after the notes (none before) or being retyped (none now) is no change.
    public static func styleChanged(base: String, now: String) -> Bool {
        let before = styleWords(base)
        let after = styleWords(now)
        if before.isEmpty || after.isEmpty { return false }
        let shared = before.intersection(after).count
        return Double(shared) / Double(before.count + after.count - shared) < 0.5
    }

    public static func change(base: Text, now: Text) -> Change {
        guard lyricsDrifted(base: base.lyrics, now: now.lyrics) else { return .none }
        return styleChanged(base: base.style, now: now.style) ? .aside : .drift
    }
}
