import Foundation

/// Writes the edited notes in the formats other tools read: ABC for ACE Music, MusicXML for
/// notation software, and a Standard MIDI File (already in `MidiFile`).
public enum ScoreExport {
    public enum Format: String, CaseIterable, Identifiable, Codable, Sendable {
        case midi
        case abc
        case musicXML

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .midi: "MIDI"
            case .abc: "ABC"
            case .musicXML: "MusicXML"
            }
        }

        public var fileExtension: String {
            switch self {
            case .midi: "mid"
            case .abc: "abc"
            case .musicXML: "musicxml"
            }
        }
    }

    public static func encode(_ score: Score, format: Format, title: String) -> Data {
        switch format {
        case .midi: MidiFile.encode(score)
        case .abc: Data(AbcWriter.encode(score, title: title).utf8)
        case .musicXML: Data(musicXML(score, title: title).utf8)
        }
    }

    public static func write(
        _ score: Score, format: Format, title: String, to url: URL
    ) throws {
        try encode(score, format: format, title: title).write(to: url, options: .atomic)
    }

    /// MusicXML 4.0 partwise: one part per track, divisions equal to the score's own PPQ, so a
    /// note's tick is its duration without rounding.
    public static func musicXML(_ score: Score, title: String) -> String {
        let ppq = max(1, score.ppq)
        let divisions = ppq * 4
        var lines = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<!DOCTYPE score-partwise PUBLIC "-//Recordare//DTD MusicXML 4.0 Partwise//EN" "http://www.musicxml.org/dtds/partwise.dtd">"#,
            "<score-partwise version=\"4.0\">",
            "  <work><work-title>\(escaped(title))</work-title></work>",
            "  <identification><encoding><software>MusicGenerateEditor</software></encoding></identification>",
            "  <part-list>",
        ]
        for (index, track) in score.tracks.enumerated() {
            lines.append(
                "    <score-part id=\"P\(index + 1)\"><part-name>\(escaped(track.name))</part-name></score-part>"
            )
        }
        lines.append("  </part-list>")

        for (index, track) in score.tracks.enumerated() {
            lines.append("  <part id=\"P\(index + 1)\">")
            lines.append(
                contentsOf: measure(
                    track, index: index, divisions: divisions, ppq: ppq,
                    tempo: score.tempoBPM, barTicks: score.barTicks,
                    beatsPerBar: score.beatsPerBar, isFirst: true))
            let bars = max(1, Int(ceil(Double(track.extent) / Double(score.barTicks))))
            for bar in 1..<max(2, bars) {
                lines.append(
                    contentsOf: measure(
                        track, index: index, divisions: divisions, ppq: ppq,
                        tempo: score.tempoBPM, barTicks: score.barTicks,
                        beatsPerBar: score.beatsPerBar, isFirst: false, bar: bar))
            }
            lines.append("  </part>")
        }
        lines.append("</score-partwise>")
        return lines.joined(separator: "\n") + "\n"
    }

    /// One bar of one part: the notes that start in it, with rests filling the gaps.
    private static func measure(
        _ track: Track, index: Int, divisions: Int, ppq: Int, tempo: Double, barTicks: Int,
        beatsPerBar: Int, isFirst: Bool, bar: Int = 0
    ) -> [String] {
        let start = bar * barTicks
        let end = start + barTicks
        var lines = ["    <measure number=\"\(bar + 1)\">"]
        if isFirst {
            lines.append("      <attributes>")
            lines.append("        <divisions>\(divisions)</divisions>")
            lines.append("        <key><fifths>0</fifths></key>")
            lines.append(
                "        <time><beats>\(beatsPerBar)</beats><beat-type>4</beat-type></time>")
            lines.append(
                "        <clef><sign>\(track.isDrum ? "percussion" : "G")</sign><line>2</line></clef>"
            )
            lines.append("      </attributes>")
            lines.append(
                "      <direction><direction-type><metronome><beat-unit>quarter</beat-unit><per-minute>\(Int(tempo.rounded()))</per-minute></metronome></direction-type><sound tempo=\"\(tempo)\"/></direction>"
            )
        }
        var cursor = start
        for note in track.notes.sorted(by: { ($0.start, $0.pitch) < ($1.start, $1.pitch) })
        where note.start < end && note.end > start {
            let noteStart = max(start, note.start)
            if noteStart > cursor {
                lines.append(rest(duration: noteStart - cursor, divisions: divisions, ppq: ppq))
            }
            lines.append(
                noteElement(
                    note, ticks: min(end, note.end) - noteStart,
                    divisions: divisions, ppq: ppq, drum: track.isDrum))
            cursor = max(cursor, min(end, note.end))
        }
        if cursor < end {
            lines.append(rest(duration: end - cursor, divisions: divisions, ppq: ppq))
        }
        lines.append("    </measure>")
        _ = index
        return lines
    }

    private static func noteElement(
        _ note: Note, ticks: Int, divisions: Int, ppq: Int, drum: Bool
    ) -> String {
        let duration = max(1, Int((Double(ticks) / Double(ppq) * Double(divisions)).rounded()))
        let step = ["C", "C", "D", "D", "E", "F", "F", "G", "G", "A", "A", "B"][note.pitch % 12]
        let alter = [0, 1, 0, 1, 0, 0, 1, 0, 1, 0, 1, 0][note.pitch % 12]
        let octave = note.pitch / 12 - 1
        var lines = ["      <note>"]
        if drum {
            lines.append(
                "        <unpitched><display-step>\(step)</display-step><display-octave>\(octave)</display-octave></unpitched>"
            )
        } else {
            lines.append("        <pitch><step>\(step)</step>")
            if alter != 0 { lines.append("          <alter>\(alter)</alter>") }
            lines.append("          <octave>\(octave)</octave></pitch>")
        }
        lines.append("        <duration>\(duration)</duration>")
        lines.append("        <voice>1</voice>")
        if drum { lines.append("        <type>quarter</type><notehead>x</notehead>") }
        lines.append("      </note>")
        return lines.joined(separator: "\n")
    }

    private static func rest(duration ticks: Int, divisions: Int, ppq: Int) -> String {
        let value = max(1, Int((Double(ticks) / Double(ppq) * Double(divisions)).rounded()))
        return "      <note><rest/><duration>\(value)</duration><voice>1</voice></note>"
    }

    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
