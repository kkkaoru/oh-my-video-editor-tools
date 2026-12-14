import Foundation

/// Turns the ABC notation ACE Music V1 Flash plans for a song into an editable score.
///
/// The dialect is the one `acemusic.generate --abc` streams: `M:`, `L:` and `Q:` headers,
/// one `V:` line per voice, then measures of notes, rests, ties and chord symbols.
public enum AbcScore {
    public struct Failure: Error, CustomStringConvertible {
        public let message: String
        public var description: String { message }
    }

    /// The last score ACE streamed into a generation session's event log.
    public static func score(inSessionAt events: URL, ppq: Int = 480) throws -> Score? {
        guard let last = abcText(inSessionAt: events) else { return nil }
        return try decode(last, ppq: ppq)
    }

    /// The last score ACE streamed into a session's event log, exactly as it wrote it.
    public static func abcText(inSessionAt events: URL) -> String? {
        guard let text = try? String(contentsOf: events, encoding: .utf8) else { return nil }
        var last: String?
        for line in text.split(separator: "\n") where line.contains("\"abc\"") {
            guard
                let data = line.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                object["event"] as? String == "abc",
                let abc = object["text"] as? String
            else { continue }
            last = abc
        }
        return last
    }

    public static func decode(_ text: String, ppq: Int = 480) throws -> Score {
        var state = State(ppq: ppq)
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("%") { continue }
            if let field = field(of: line) {
                state.apply(field: field.name, value: field.value)
            } else {
                state.parseMusic(line)
            }
        }
        let tracks = state.order.compactMap { id -> Track? in
            guard let lane = state.lanes[id], !lane.notes.isEmpty else { return nil }
            return Track(name: lane.name, notes: lane.notes)
        }
        guard !tracks.isEmpty else { throw Failure(message: "the score has no notes") }
        return Score(ppq: ppq, tempoBPM: state.tempo, tracks: tracks)
    }

    private static func field(of line: String) -> (name: String, value: String)? {
        guard line.count >= 2, line[line.index(after: line.startIndex)] == ":" else { return nil }
        let name = String(line.first!).uppercased()
        guard "XTM LQVKWZP".contains(name) else { return nil }
        return (name, String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces))
    }

    private struct Lane {
        var name: String
        var notes: [Note] = []
        var cursor = 0.0
        var accidentals: [String: Int] = [:]
        var tie: Int?
    }

    private struct State {
        let ppq: Int
        var unit = 0.125
        var tempo = 120.0
        var key = KeySignature()
        var lanes: [String: Lane] = [:]
        var order: [String] = []
        var current = ""

        init(ppq: Int) { self.ppq = ppq }

        mutating func apply(field name: String, value: String) {
            switch name {
            case "L":
                if let (numerator, denominator) = fraction(value), numerator > 0, denominator > 0 {
                    unit = Double(numerator) / Double(denominator)
                }
            case "M":
                break
            case "Q":
                if let tempo = tempoValue(value) { self.tempo = tempo }
            case "K":
                key = KeySignature(value)
            case "V":
                let id = value.split(separator: " ").first.map(String.init) ?? ""
                current = id
                if lanes[id] == nil {
                    lanes[id] = Lane(name: voiceName(in: value) ?? id)
                    order.append(id)
                } else if let name = voiceName(in: value) {
                    lanes[id]?.name = name
                }
            default:
                break
            }
        }

        mutating func parseMusic(_ line: String) {
            if current.isEmpty {
                current = ""
                if lanes[""] == nil {
                    lanes[""] = Lane(name: "Music")
                    order.append("")
                }
            }
            guard var lane = lanes[current] else { return }
            let chars = Array(line)
            var index = 0
            while index < chars.count {
                let character = chars[index]
                switch character {
                case "%":
                    index = chars.count
                case "\"":
                    index = skipChord(chars, from: index)
                case "|", ":", "[", "]", "{", "}", "!", "+", "~", "\\", " ", "\t":
                    if character == "|" || character == ":" { lane.accidentals.removeAll() }
                    if character == "{" {
                        index = skipGrace(chars, from: index)
                    } else {
                        index += 1
                    }
                case "z", "x":
                    index += 1
                    let length = duration(chars, &index)
                    lane.cursor += length * unitTicks
                    lane.tie = nil
                case "^", "_", "=":
                    var accidental = character == "^" ? 1 : (character == "_" ? -1 : 0)
                    var cursor = index + 1
                    while cursor < chars.count, chars[cursor] == character {
                        accidental += character == "=" ? 0 : (character == "^" ? 1 : -1)
                        cursor += 1
                    }
                    guard cursor < chars.count, let semitone = Self.semitone(chars[cursor]) else {
                        index = cursor
                        continue
                    }
                    index = cursor + 1
                    index = addNote(
                        semitone: semitone, accidental: accidental, chars: chars, index: &index,
                        lane: &lane
                    )
                case "A", "B", "C", "D", "E", "F", "G", "a", "b", "c", "d", "e", "f", "g":
                    index += 1
                    index = addNote(
                        semitone: Self.semitone(character)!, accidental: nil, chars: chars,
                        index: &index,
                        lane: &lane
                    )
                case "-":
                    lane.tie = lane.notes.count - 1
                    index += 1
                default:
                    index += 1
                }
            }
            lanes[current] = lane
        }

        private var unitTicks: Double { Double(ppq) * 4 * unit }

        private mutating func addNote(
            semitone: Int, accidental: Int?, chars: [Character], index: inout Int, lane: inout Lane
        ) -> Int {
            let letter = Character(String(Self.letters[Self.semitoneLetter(semitone)]))
            var octave = chars[index - 1].isUppercase ? 4 : 5
            while index < chars.count, chars[index] == "'" || chars[index] == "," {
                octave += chars[index] == "'" ? 1 : -1
                index += 1
            }
            let length = duration(chars, &index)
            let slot = "\(letter)\(octave)"
            let applied: Int
            if let accidental {
                applied = accidental
                lane.accidentals[slot] = accidental
            } else if let remembered = lane.accidentals[slot] {
                applied = remembered
            } else {
                applied = key.accidental(for: letter)
            }
            let pitch = max(0, min(127, 12 * (octave + 1) + semitone + applied))
            let ticks = max(1, Int((length * unitTicks).rounded()))

            if let tie = lane.tie, tie >= 0, tie < lane.notes.count, lane.notes[tie].pitch == pitch
            {
                lane.notes[tie].length += ticks
                lane.cursor += Double(ticks)
                lane.tie = lane.notes.count - 1
                return index
            }
            lane.notes.append(Note(pitch: pitch, start: Int(lane.cursor.rounded()), length: ticks))
            lane.cursor += Double(ticks)
            lane.tie = lane.notes.count - 1
            return index
        }

        /// A note's length in units: a bare number, a fraction, or nothing for one unit.
        private func duration(_ chars: [Character], _ index: inout Int) -> Double {
            var number = 0.0
            var seen = false
            while index < chars.count, let digit = chars[index].wholeNumberValue {
                number = number * 10 + Double(digit)
                seen = true
                index += 1
            }
            if index < chars.count, chars[index] == "/" {
                index += 1
                var denominator = 0.0
                var seenDenominator = false
                while index < chars.count, let digit = chars[index].wholeNumberValue {
                    denominator = denominator * 10 + Double(digit)
                    seenDenominator = true
                    index += 1
                }
                if !seenDenominator { denominator = 2 }
                return (seen ? number : 1) / max(1, denominator)
            }
            return seen ? number : 1
        }

        private func skipChord(_ chars: [Character], from index: Int) -> Int {
            var cursor = index + 1
            while cursor < chars.count, chars[cursor] != "\"" { cursor += 1 }
            return min(chars.count, cursor + 1)
        }

        private func skipGrace(_ chars: [Character], from index: Int) -> Int {
            var cursor = index + 1
            while cursor < chars.count, chars[cursor] != "}" { cursor += 1 }
            return min(chars.count, cursor + 1)
        }

        private func voiceName(in value: String) -> String? {
            guard let start = value.range(of: "name=\"") else { return nil }
            let rest = value[start.upperBound...]
            guard let end = rest.firstIndex(of: "\"") else { return nil }
            return String(rest[..<end])
        }

        private func tempoValue(_ value: String) -> Double? {
            guard let equals = value.lastIndex(of: "=") else { return nil }
            return Double(value[value.index(after: equals)...].trimmingCharacters(in: .whitespaces))
        }

        private func fraction(_ value: String) -> (Int, Int)? {
            let parts = value.split(separator: "/")
            guard parts.count == 2, let numerator = Int(parts[0]), let denominator = Int(parts[1])
            else { return nil }
            return (numerator, denominator)
        }

        private static func semitone(_ character: Character) -> Int? {
            switch character {
            case "C", "c": 0
            case "D", "d": 2
            case "E", "e": 4
            case "F", "f": 5
            case "G", "g": 7
            case "A", "a": 9
            case "B", "b": 11
            default: nil
            }
        }

        private static func semitoneLetter(_ semitone: Int) -> Int {
            [0, 0, 1, 1, 2, 3, 3, 4, 4, 5, 5, 6][max(0, min(11, semitone))]
        }

        private static let letters = Array("CDEFGAB")
    }

    /// The sharps or flats a key signature puts on each letter.
    private struct KeySignature {
        private var accidentals: [Character: Int] = [:]

        init() {}

        init(_ value: String) {
            let tonic = value.split(separator: " ").first.map(String.init) ?? "C"
            let letters = Array(tonic)
            guard let letter = letters.first, "ABCDEFG".contains(letter) else { return }
            var semitone = Self.pitchClass(letter)
            var index = 1
            while index < letters.count, letters[index] == "#" || letters[index] == "b" {
                semitone += letters[index] == "#" ? 1 : -1
                index += 1
            }
            let rest = tonic.dropFirst(index).lowercased()
            if rest.hasPrefix("m"), !rest.hasPrefix("maj") { semitone += 3 }
            let major = Self.majorName(for: (semitone % 12 + 12) % 12)
            let count = Self.sharpsOrFlats[major] ?? 0
            if count > 0 {
                for letter in "FCGDAEB".prefix(count) { accidentals[letter] = 1 }
            } else if count < 0 {
                for letter in "BEADGCF".prefix(-count) { accidentals[letter] = -1 }
            }
        }

        func accidental(for letter: Character) -> Int { accidentals[letter] ?? 0 }

        private static func pitchClass(_ letter: Character) -> Int {
            ["C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11][letter] ?? 0
        }

        private static func majorName(for pitchClass: Int) -> String {
            ["C", "Db", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"][pitchClass]
        }

        /// Sharps are positive, flats negative, counted along the circle of fifths.
        private static let sharpsOrFlats: [String: Int] = [
            "C": 0, "G": 1, "D": 2, "A": 3, "E": 4, "B": 5, "F#": 6, "C#": 7,
            "F": -1, "Bb": -2, "Eb": -3, "Ab": -4, "Db": -5, "Gb": -6, "Cb": -7,
        ]
    }
}
