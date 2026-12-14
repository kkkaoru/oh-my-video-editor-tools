import Foundation

/// Writes an edited score back as ABC notation, the dialect ACE Music V1 Flash takes as
/// `--score` (a cover). `AbcScore.decode` reads what this writes, so a score survives a round
/// trip through the model.
public enum AbcWriter {
    /// Four beats to the bar, thirty-second-note units, as ACE's own plans use.
    private static let unit = 1.0 / 32.0

    public static func encode(_ score: Score, title: String = "Score") -> String {
        let ppq = score.ppq
        let unitTicks = Double(ppq) * 4 * unit
        let barTicks = score.barTicks
        let bars = max(1, Int(ceil(Double(score.extent) / Double(barTicks))))

        var lines = [
            "X:1", "T:\(title)", "M:\(score.meter)", "L:1/32",
            "Q:1/4=\(number(score.tempoBPM))",
        ]
        for (index, track) in score.tracks.enumerated() {
            lines.append(
                "V: \(index + 1) clef=treble name=\"\(safe(track.name))\" snm=\"\(safe(track.name))\""
            )
        }
        lines.append("K:C")
        for (index, track) in score.tracks.enumerated() {
            lines.append("V: \(index + 1)")
            // The harmony goes on the first voice only, as a lead sheet does, so a cover reads
            // one chord per bar instead of one per voice.
            let chords = index == 0 ? score.chords : [:]
            lines.append(
                contentsOf: body(
                    track, bars: bars, barTicks: barTicks, unitTicks: unitTicks, chords: chords))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// One voice, bar by bar, each bar closed with `|` so ACE can cut a complete prefix.
    private static func body(
        _ track: Track, bars: Int, barTicks: Int, unitTicks: Double, chords: [Int: String]
    ) -> [String] {
        var lines: [String] = []
        for bar in 0..<bars {
            let start = bar * barTicks
            let end = start + barTicks
            var line = chordSymbol(chords[bar])
            var cursor = start
            for note in track.notes.sorted(by: { ($0.start, $0.pitch) < ($1.start, $1.pitch) })
            where note.start < end && note.end > start {
                let noteStart = max(start, note.start)
                let noteEnd = min(end, note.end)
                if noteStart > cursor { line += rest(noteStart - cursor, unitTicks: unitTicks) }
                line += token(note.pitch, ticks: noteEnd - noteStart, unitTicks: unitTicks)
                cursor = max(cursor, noteEnd)
            }
            if cursor < end { line += rest(end - cursor, unitTicks: unitTicks) }
            lines.append(line + "|")
        }
        return lines
    }

    /// `"Am"` in front of the bar, which is how this dialect carries a chord.
    private static func chordSymbol(_ chord: String?) -> String {
        guard let chord else { return "" }
        let cleaned = chord.filter { !"\"\n".contains($0) }.trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "" : "\"\(cleaned)\""
    }

    private static func rest(_ ticks: Int, unitTicks: Double) -> String {
        "z" + count(ticks, unitTicks: unitTicks)
    }

    private static func token(_ pitch: Int, ticks: Int, unitTicks: Double) -> String {
        let clamped = min(127, max(0, pitch))
        let names: [(String, Int)] = [
            ("C", 0), ("^C", 1), ("D", 2), ("^D", 3), ("E", 4), ("F", 5),
            ("^F", 6), ("G", 7), ("^G", 8), ("A", 9), ("^A", 10), ("B", 11),
        ]
        let (name, semitone) = names[clamped % 12]
        // Uppercase letters sit at octave 4 in this dialect; `,` and `'` move from there.
        let octave = clamped / 12 - 1
        var marks = ""
        if octave < 4 { marks = String(repeating: ",", count: 4 - octave) }
        if octave > 4 { marks = String(repeating: "'", count: octave - 4) }
        _ = semitone
        return name + marks + count(ticks, unitTicks: unitTicks)
    }

    /// A length in units: whole counts as a bare number, anything else as a fraction.
    private static func count(_ ticks: Int, unitTicks: Double) -> String {
        let units = max(1.0, (Double(ticks) / unitTicks).rounded())
        if units == 1 { return "" }
        if units.rounded() == units { return String(Int(units)) }
        return "\(Int(units * 2))/2"
    }

    private static func number(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.2f", value)
    }

    /// ABC header values end at a newline and quotes, so both are dropped.
    private static func safe(_ text: String) -> String {
        text.replacingOccurrences(of: "\"", with: "'")
            .replacingOccurrences(of: "\n", with: " ")
            .prefix(60)
            .description
    }
}
