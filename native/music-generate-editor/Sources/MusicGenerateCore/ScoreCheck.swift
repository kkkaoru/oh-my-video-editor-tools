import Foundation

/// What is wrong with a score before it is handed to an engine, or exported.
///
/// The engines sing the notes as written, so a note above the singable range or two notes on the
/// same pitch at the same time does not fail loudly: it comes back as a strange take. These checks
/// say so first, in the score editor, where it can be fixed.
public enum ScoreCheck {
    public struct Issue: Hashable, Identifiable, Sendable {
        public enum Severity: String, Sendable {
            case problem, note

            public var label: String { self == .problem ? "Problem" : "Note" }
        }

        public let id = UUID()
        public var severity: Severity
        public var message: String
        /// The bar to jump to, when the problem sits somewhere in the song.
        public var bar: Int?

        public init(severity: Severity, message: String, bar: Int? = nil) {
            self.severity = severity
            self.message = message
            self.bar = bar
        }
    }

    /// The range ACE Music V1 Flash and YuE2 can sing, in MIDI pitches.
    public static let singable: ClosedRange<Int> = 36...84

    public static func issues(in score: Score, backend: GenerationBackend) -> [Issue] {
        var found: [Issue] = []
        if score.noteCount == 0 {
            found.append(Issue(severity: .problem, message: "The score has no notes yet."))
            return found
        }
        let notes = score.tracks.flatMap(\.notes)
        let barTicks = score.barTicks
        if let low = notes.map(\.pitch).min(), low < singable.lowerBound {
            let first = notes.filter { $0.pitch == low }.map(\.start).min() ?? 0
            found.append(
                Issue(
                    severity: .problem,
                    message: "\(Pitch.name(for: low)) is below what \(backend.label) sings.",
                    bar: first / barTicks))
        }
        if let high = notes.map(\.pitch).max(), high > singable.upperBound {
            let first = notes.filter { $0.pitch == high }.map(\.start).min() ?? 0
            found.append(
                Issue(
                    severity: .problem,
                    message: "\(Pitch.name(for: high)) is above what \(backend.label) sings.",
                    bar: first / barTicks))
        }
        for track in score.tracks {
            let overlaps = overlappingPairs(in: track)
            if overlaps > 0 {
                found.append(
                    Issue(
                        severity: .note,
                        message:
                            "\(track.name): \(overlaps) note\(overlaps == 1 ? "" : "s") share a pitch at the same time.",
                        bar: firstOverlapBar(in: track, ppq: max(1, score.ppq))))
            }
        }
        if score.tracks.count > 4 {
            found.append(
                Issue(
                    severity: .note,
                    message: "\(score.tracks.count) tracks: the engines follow the first four."))
        }
        if found.isEmpty {
            found.append(Issue(severity: .note, message: "The score is ready to sing."))
        }
        return found
    }

    /// The bar of the first pair of notes that sound together on one pitch.
    public static func firstOverlapBar(in track: Track, ppq: Int) -> Int? {
        let byPitch = Dictionary(grouping: track.notes, by: \.pitch)
        var earliest: Int?
        for (_, notes) in byPitch {
            let sorted = notes.sorted { $0.start < $1.start }
            for (index, note) in sorted.enumerated().dropFirst()
            where note.start < sorted[index - 1].end {
                earliest = min(earliest ?? note.start, note.start)
            }
        }
        return earliest.map { $0 / (max(1, ppq) * 4) }
    }

    /// Notes on the same pitch that sound together.
    public static func overlappingPairs(in track: Track) -> Int {
        var count = 0
        let byPitch = Dictionary(grouping: track.notes, by: \.pitch)
        for (_, notes) in byPitch {
            let sorted = notes.sorted { $0.start < $1.start }
            for (index, note) in sorted.enumerated().dropFirst() {
                let previous = sorted[index - 1]
                if note.start < previous.end { count += 1 }
            }
        }
        return count
    }
}

/// Where each word of the lyrics falls on the timeline, so the score can be read by its words.
public enum Lyrics {
    /// Splits the lyrics into lines of words and gives each line an even share of the bars.
    /// Line breaks in the lyrics start a new line; a line too long for one row is wrapped.
    public static func rows(_ lyrics: String, bars: Int) -> [Row] {
        let lines = lyrics.split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return [] }
        let totalBars = max(1, bars)
        var rows: [Row] = []
        for (index, line) in lines.enumerated() {
            // Each line owns a slice of the song, in order, so the words stay with their bar.
            let first = index * totalBars / lines.count + 1
            let last = max(first, (index + 1) * totalBars / lines.count)
            rows.append(Row(text: line, firstBar: first, lastBar: last))
        }
        return rows
    }

    public struct Row: Hashable, Identifiable, Sendable {
        public let id = UUID()
        public var text: String
        public var firstBar: Int
        public var lastBar: Int

        public init(text: String, firstBar: Int, lastBar: Int) {
            self.text = text
            self.firstBar = firstBar
            self.lastBar = lastBar
        }

        public var barLabel: String {
            firstBar == lastBar ? "bar \(firstBar)" : "bars \(firstBar)–\(lastBar)"
        }
    }
}
