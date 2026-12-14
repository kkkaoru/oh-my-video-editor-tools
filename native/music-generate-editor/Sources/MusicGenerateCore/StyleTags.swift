import Foundation

/// The style of a song, read off its prompt: a tag list becomes pills, a sentence stays one line.
///
/// Engines accept both — a comma list of short tags or a described sentence — and a sentence cut
/// into pills would read as nonsense, so anything long or unpunctuated is left whole.
public enum StyleTags {
    /// The longest a piece may be and still count as a tag.
    public static let tagLength = 40

    public static func tags(from text: String) -> [String] {
        let parts =
            text
            .split(separator: ",", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard parts.count >= 2, parts.allSatisfy({ $0.count <= tagLength }) else { return [] }
        return parts
    }

    /// True when a tag list has a tag written in another script than Latin.
    ///
    /// The engines read style tags in English, so a quiet line under the prompt says so. A
    /// described sentence is left alone: it is not a tag, and its language is the singer's.
    public static func hasNonLatinTag(_ text: String) -> Bool {
        let parts = tags(from: text)
        guard !parts.isEmpty else { return false }
        guard let nonLatin = try? NSRegularExpression(pattern: "(?!\\p{Script=Latin})\\p{L}") else {
            return false
        }
        return parts.contains { part in
            nonLatin.firstMatch(in: part, range: NSRange(part.startIndex..., in: part)) != nil
        }
    }

    /// The pills to draw: the first `max` tags, and how many were left out.
    public static func pills(from text: String, max: Int = 4) -> (shown: [String], hidden: Int) {
        let tags = tags(from: text)
        guard tags.count > max else { return (tags, 0) }
        return (Array(tags.prefix(max)), tags.count - max)
    }
}
