import Foundation

/// Everything a song needs, written from one phrase: its name, the caption the engine reads, its
/// form and its words.
///
/// The prompt model answers in labelled lines, so the whole song lands in one pass instead of
/// three trips (a caption, a name, then the words).
public struct IdeaComposition: Hashable, Sendable {
    public var title: String
    public var caption: String
    public var sections: [String]
    public var lyrics: String

    public init(
        title: String = "", caption: String = "", sections: [String] = [], lyrics: String = ""
    ) {
        self.title = title
        self.caption = caption
        self.sections = sections
        self.lyrics = lyrics
    }

    /// Nothing usable came back, so nothing should be written into the song.
    public var isEmpty: Bool {
        title.isEmpty && caption.isEmpty && sections.isEmpty && lyrics.isEmpty
    }

    /// The section names the song should end up with: the ones the model listed, else the lyric
    /// sheet's own headers in the order they appear.
    static func sectionNames(listed: String, lyrics: String) -> [String] {
        let named = listed.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if !named.isEmpty { return Array(named.prefix(8)) }
        var seen: [String] = []
        for line in lyrics.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("["), text.hasSuffix("]") else { continue }
            let name = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !seen.contains(name) else { continue }
            seen.append(name)
        }
        return Array(seen.prefix(8))
    }

    /// Reads the model's reply. A small model sometimes drops a label or wraps them in `**`, so
    /// the bold markers are stripped from every line first, the labels are read loosely and the
    /// lyric sheet is taken by its `[Section]` headers.
    public static func parse(_ text: String) -> IdeaComposition {
        let cleaned = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                var clean = line.trimmingCharacters(in: .whitespaces)
                while clean.hasPrefix("*") { clean.removeFirst() }
                while clean.hasSuffix("*") { clean.removeLast() }
                return clean.trimmingCharacters(in: .whitespaces)
            }
            .joined(separator: "\n")
        func value(of label: String) -> String {
            for line in cleaned.split(separator: "\n") {
                guard line.lowercased().hasPrefix(label.lowercased()) else { continue }
                return line.dropFirst(label.count)
                    .trimmingCharacters(in: CharacterSet(charactersIn: " :：*"))
                    .trimmingCharacters(in: .whitespaces)
            }
            return ""
        }
        let lyrics = PromptAssistant.parseLyrics(cleaned)
        return IdeaComposition(
            title: value(of: "TITLE:"),
            caption: value(of: "CAPTION:"),
            sections: sectionNames(listed: value(of: "SECTIONS:"), lyrics: lyrics),
            lyrics: lyrics
        )
    }
}
