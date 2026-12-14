import Foundation

/// Names a song from what it says: the line the words come back to most often, the way a hook
/// names a track. Instrumentals fall back to the description, then to a neutral name.
public enum TitleSuggester {
    /// Strips the section labels the lyrics carry ("[Chorus]", "Verse 2:") so they never become
    /// a title.
    static func isLabel(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") { return true }
        return trimmed.hasSuffix(":")
    }

    /// The lines of the lyrics that are words, with their repeat counts.
    static func counts(_ lyrics: String) -> [(line: String, count: Int)] {
        var order: [String] = []
        var seen: [String: Int] = [:]
        for raw in lyrics.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !isLabel(line) else { continue }
            if seen[line] == nil { order.append(line) }
            seen[line, default: 0] += 1
        }
        return order.map { (line: $0, count: seen[$0] ?? 0) }
    }

    /// The title the words suggest: the most repeated line, shortened to a few words, or the
    /// first words of the description when there are no lyrics.
    public static func suggest(lyrics: String, prompt: String, fallback: String = "Untitled")
        -> String
    {
        let ranked = counts(lyrics).enumerated().sorted { lhs, rhs in
            // Repetition wins; ties keep the line's own order, so the chorus that opens the song
            // is preferred over a later one with the same count.
            lhs.element.count == rhs.element.count
                ? lhs.offset < rhs.offset : lhs.element.count > rhs.element.count
        }
        if let hook = ranked.first?.element.line, hook.count > 0 {
            return shorten(hook)
        }
        let words = prompt.split(separator: " ").prefix(4).joined(separator: " ")
        return words.isEmpty ? fallback : shorten(words)
    }

    /// The names a bulk run would give, and the names it replaces so one press puts them back.
    /// A song whose words suggest its own name is left out, so a run only touches what changes.
    public static func renames(_ projects: [Project]) -> (new: [UUID: String], old: [UUID: String])
    {
        var fresh: [UUID: String] = [:]
        var before: [UUID: String] = [:]
        for project in projects {
            let title = suggest(
                lyrics: project.lyrics, prompt: project.prompt, fallback: project.title)
            guard !title.isEmpty, title != project.title else { continue }
            fresh[project.id] = title
            before[project.id] = project.title
        }
        return (fresh, before)
    }

    /// A title is a phrase, not a paragraph: keep at most six words and drop a trailing comma or
    /// full stop.
    static func shorten(_ line: String) -> String {
        let words = line.split(separator: " ").prefix(6).joined(separator: " ")
        return words.trimmingCharacters(in: CharacterSet(charactersIn: " ,.;:!?—-"))
    }
}
