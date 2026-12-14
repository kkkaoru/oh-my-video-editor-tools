import Foundation

/// Which notes a line of the lyrics is sung on.
///
/// The words under the melody are the editor's guess, not what the engine will sing: the lyrics say
/// what the lines are, and the vocal notes say where the phrases are. Nothing here changes the
/// score; it only says which notes each line lands on, so a line with more syllables than notes can
/// be seen before the song is generated.
public enum LyricsMap {
    /// One sung line of the lyrics, with the notes it is expected to land on.
    public struct Line: Identifiable, Hashable, Sendable {
        /// "<section>:<index>", stable while the score is edited.
        public var id: String
        public var text: String
        public var syllables: [String]
        /// Ticks the line covers: its first note to the end of its last.
        public var start: Int
        public var end: Int
        /// The notes it is expected to be sung on.
        public var noteCount: Int
        /// Their pitches, in the order they are sung.
        public var pitches: [Int]
        /// The section the line falls in; empty for a score with no sections.
        public var section: String

        /// The line has more syllables than notes, so at least one syllable has nowhere to go.
        public var isShort: Bool { syllables.count > noteCount }
    }

    /// A block of the lyrics — the lines under one "[Chorus]" tag, or the untagged ones.
    public struct Block: Hashable, Sendable {
        /// The tag as written, without the brackets; empty for untagged lines.
        public var tag: String
        /// The tag in lower case, which is what a section is matched on.
        public var kind: String
        public var lines: [String]
    }

    // MARK: Syllables

    private static let ruVowels = Set("аеёиоуыэюя")
    private static let enVowels = Set("aeiouy")

    /// A word split into the syllables it is sung on.
    ///
    /// English and Russian are syllabified; anything else (Japanese, say) is one syllable per word,
    /// because guessing at a script whose syllables are not letters would be worse than not trying.
    public static func syllables(inWord word: String) -> [String] {
        guard !word.isEmpty else { return [] }
        if word.range(of: "[а-яё]", options: [.regularExpression, .caseInsensitive]) != nil {
            return russian(word)
        }
        if word.range(of: "[a-z]", options: [.regularExpression, .caseInsensitive]) != nil {
            return english(word)
        }
        return [word]
    }

    /// The syllables of a line as they are drawn: punctuation dropped, a hyphen after every
    /// syllable but the word's last.
    public static func syllables(inLine line: String) -> [String] {
        let cleaned =
            line
            .replacingOccurrences(of: "[‐-―\\-]+", with: " ", options: .regularExpression)
            .replacingOccurrences(
                of: "[^\\p{L}\\p{N}'’\\s]+", with: " ", options: .regularExpression)
        var out: [String] = []
        for raw in cleaned.split(whereSeparator: \.isWhitespace) {
            let word = raw.trimmingCharacters(in: CharacterSet(charactersIn: "'’"))
            guard !word.isEmpty else { continue }
            let parts = syllables(inWord: word)
            for (index, part) in parts.enumerated() {
                out.append(index < parts.count - 1 ? part + "-" : part)
            }
        }
        return out
    }

    private static func russian(_ word: String) -> [String] {
        var parts: [String] = []
        var current = ""
        for character in word {
            current.append(character)
            if ruVowels.contains(Character(character.lowercased())) {
                parts.append(current)
                current = ""
            }
        }
        guard !parts.isEmpty else { return [word] }
        if !current.isEmpty { parts[parts.count - 1] += current }
        return parts
    }

    private static func english(_ word: String) -> [String] {
        let lower = Array(word.lowercased())
        func isVowel(_ index: Int) -> Bool {
            guard index >= 0, index < lower.count else { return false }
            let character = lower[index]
            guard enVowels.contains(character) else { return false }
            // y is a consonant at the start of a word or before a vowel ("you", "yes").
            if character == "y" {
                if index == 0 { return false }
                if index + 1 < lower.count, "aeiou".contains(lower[index + 1]) { return false }
            }
            return true
        }
        var groups: [(Int, Int)] = []
        var index = 0
        while index < lower.count {
            guard isVowel(index) else {
                index += 1
                continue
            }
            var end = index
            while end + 1 < lower.count, isVowel(end + 1) { end += 1 }
            groups.append((index, end))
            index = end + 1
        }
        guard groups.count > 1 else { return [word] }
        // A silent final -e ("time"), -es ("makes") and -ed ("walked") are not syllables.
        let last = groups[groups.count - 1]
        let letters = String(lower)
        if last.0 == last.1, last.0 == lower.count - 1 {
            let silentE = letters.hasSuffix("e") && !letters.hasSuffix("le")
            if silentE { groups.removeLast() }
        } else if last.0 == last.1, last.0 == lower.count - 2 {
            let endsWith = { (suffix: String) in letters.hasSuffix(suffix) }
            let silentEs =
                endsWith("es") && !endsWith("ses") && !endsWith("zes") && !endsWith("xes")
                && !endsWith("ches") && !endsWith("shes") && !endsWith("ges") && !endsWith("ces")
            let silentEd = endsWith("ed") && !endsWith("ted") && !endsWith("ded")
            if silentEs || silentEd { groups.removeLast() }
        }
        guard groups.count > 1 else { return [word] }
        // One consonant between two vowel groups goes to the next syllable; of more, the first stays.
        var cuts: [Int] = []
        for group in 1..<groups.count {
            let from = groups[group - 1].1 + 1
            let to = groups[group].0
            cuts.append(to - from <= 1 ? from : from + 1)
        }
        var out: [String] = []
        var previous = 0
        for cut in cuts where cut > previous && cut < word.count {
            let from = word.index(word.startIndex, offsetBy: previous)
            let to = word.index(word.startIndex, offsetBy: cut)
            out.append(String(word[from..<to]))
            previous = cut
        }
        let from = word.index(word.startIndex, offsetBy: previous)
        out.append(String(word[from...]))
        return out.filter { !$0.isEmpty }
    }

    // MARK: Blocks

    /// The lyrics split into their tagged blocks, keeping the order they are written in.
    public static func blocks(_ lyrics: String) -> [Block] {
        var out: [Block] = []
        for raw in lyrics.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let tag = tagName(line)
            if let tag {
                out.append(Block(tag: tag, kind: tag.lowercased(), lines: []))
                continue
            }
            if out.isEmpty { out.append(Block(tag: "", kind: "verse", lines: [])) }
            out[out.count - 1].lines.append(line)
        }
        return out.filter { !$0.lines.isEmpty || !$0.tag.isEmpty }
    }

    /// "[Chorus]" or "(Chorus)" names the block that follows.
    private static func tagName(_ line: String) -> String? {
        for (open, close) in [("[", "]"), ("(", ")")] {
            if line.hasPrefix(open), line.hasSuffix(close), line.count > 2 {
                return String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    // MARK: The map

    /// The lyrics laid over the score's vocal notes.
    ///
    /// Each section takes the block of its own name, in order: the second verse block for the second
    /// verse, and a chorus the lyrics do not write out again repeats the last chorus, which is how
    /// songs are usually written down. A score with no sections is one block from start to end.
    public static func lines(
        score: Score, lyrics: String, sections: [SongSection], vocalTrackID: UUID? = nil
    ) -> [Line] {
        let blocks = blocks(lyrics)
        guard blocks.contains(where: { !$0.lines.isEmpty }) else { return [] }
        let vocal =
            score.tracks.first { $0.id == vocalTrackID }
            ?? score.vocalTrack
            ?? score.tracks.first
        guard let vocal, !vocal.notes.isEmpty else { return [] }
        let notes = vocal.notes.sorted { $0.start < $1.start }
        let bar = score.barTicks

        var used = Set<Int>()
        var out: [Line] = []
        if sections.isEmpty {
            for block in blocks { used.insert(blocks.firstIndex(of: block) ?? 0) }
            let texts = blocks.flatMap(\.lines)
            out = place(texts, on: notes, id: "all", from: 0, to: score.extent, section: "")
        } else {
            var seen: [String: Int] = [:]
            for section in sections.sorted(by: { $0.startBar < $1.startBar }) {
                let kind = section.name.lowercased()
                let order = seen[kind] ?? 0
                seen[kind] = order + 1
                let same = blocks.indices.filter { blocks[$0].kind == kind }
                var chosen = order < same.count ? same[order] : nil
                if chosen == nil, kind == "chorus", let last = same.last { chosen = last }
                guard let chosen else { continue }
                used.insert(chosen)
                let from = max(0, (section.startBar - 1) * bar)
                let to = from + max(1, section.bars) * bar
                out += place(
                    blocks[chosen].lines, on: notes.filter { $0.start >= from && $0.start < to },
                    id: section.id.uuidString.prefix(8).description, from: from, to: to,
                    section: section.name)
            }
        }
        return out
    }

    /// The lines of one block placed on the notes of one range.
    private static func place(
        _ texts: [String], on notes: [Note], id: String, from: Int, to: Int, section: String
    ) -> [Line] {
        guard !texts.isEmpty else { return [] }
        let syllables = texts.map { LyricsMap.syllables(inLine: $0) }
        let starts = split(
            notes: notes, syllableCounts: syllables.map(\.count), from: from, to: to)
        return texts.enumerated().map { index, text in
            let first = index < starts.count ? starts[index] : notes.count
            let last = index + 1 < starts.count ? starts[index + 1] : notes.count
            let chosen = first < last ? Array(notes[first..<last]) : []
            let share =
                from + Int((Double(to - from) * Double(index) / Double(texts.count)).rounded())
            let shareEnd =
                from + Int((Double(to - from) * Double(index + 1) / Double(texts.count)).rounded())
            return Line(
                id: "\(id):\(index)",
                text: text,
                syllables: syllables[index],
                start: chosen.first?.start ?? share,
                end: chosen.last?.end ?? shareEnd,
                noteCount: chosen.count,
                pitches: chosen.map(\.pitch),
                section: section)
        }
    }

    /// Which note each line starts on.
    ///
    /// A line takes the notes between two boundaries, and the boundaries are chosen to keep each
    /// line close to its syllable count, preferring to break where the melody already rests. When the
    /// block has fewer notes than syllables the shortage is shared out rather than landing on one
    /// line, because that is the case the marking is there to show.
    static func split(notes: [Note], syllableCounts: [Int], from: Int, to: Int) -> [Int] {
        let count = notes.count
        let lines = syllableCounts.count
        guard lines > 0 else { return [] }
        guard count > 0 else { return Array(repeating: 0, count: lines) }
        let infinity = Double.infinity
        var cost = Array(repeating: Array(repeating: infinity, count: count + 1), count: lines + 1)
        var origin = Array(repeating: Array(repeating: -1, count: count + 1), count: lines + 1)
        cost[0][0] = 0
        func misfit(_ notes: Int, _ syllables: Int) -> Double {
            let difference = Double(abs(notes - syllables))
            return difference + 0.02 * difference * difference
                + (notes == 0 && syllables > 0 ? 4 : 0)
        }
        func gap(_ index: Int) -> Double {
            guard index > 0, index < count else { return 0 }
            let rest = notes[index].start - notes[index - 1].end
            // A break where the melody rests costs nothing; between touching notes it costs most.
            return rest > 0 ? 2.5 : 5
        }
        for line in 0..<lines {
            for first in 0...count where cost[line][first] < infinity {
                for next in first...count {
                    let value =
                        cost[line][first] + misfit(next - first, syllableCounts[line])
                        + (line < lines - 1 ? gap(next) : 0)
                    if value < cost[line + 1][next] {
                        cost[line + 1][next] = value
                        origin[line + 1][next] = first
                    }
                }
            }
        }
        var starts = Array(repeating: 0, count: lines)
        var cursor = count
        for line in stride(from: lines, through: 1, by: -1) {
            let first = origin[line][cursor]
            starts[line - 1] = max(0, first)
            cursor = max(0, first)
        }
        return starts
    }
}
