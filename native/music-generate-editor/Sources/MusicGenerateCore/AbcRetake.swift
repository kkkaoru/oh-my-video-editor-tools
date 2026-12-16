import Foundation

/// "Redo from bar N" of an ACE Music take: the engine keeps the opening of the take's own score and
/// writes the rest again (`acemusic` `Session.fork_score`). The engine takes only a byte-exact prefix
/// of the score it wrote, ending on a bar line, so the cut is made in the take's own ABC text and
/// only where every voice has finished a bar: the engine writes its voices in blocks (four bars of
/// Vocal, then the same four of Ins), so inside a block the voices stand at different bars.
public enum AbcRetake {
    public struct Cut: Sendable, Equatable {
        /// The opening of the take's score to send, exactly as written.
        public let prefix: String
        /// Whole bars every voice keeps: the new take is written again from bar `bars + 1` on.
        public let bars: Int
    }

    /// The latest place in `abc` where no voice has more than `keep` whole bars and every voice has
    /// at least one, or nil. `keep` is the number of bars to keep.
    public static func cutBefore(_ abc: String, keep: Int) -> Cut? {
        guard keep >= 1 else { return nil }
        let bytes = Array(abc.utf8)
        guard let bodyStart = bodyStart(bytes) else { return nil }
        let lines = lineRanges(bytes, from: bodyStart)

        // The voices first, so a voice that comes in later still counts: it has kept no bars before.
        var voices: Set<String> = []
        for line in lines {
            if let name = fieldName(bytes, line, UInt8(ascii: "V")) {
                voices.insert(name)
            }
            var index = line.start
            while index + 2 < line.end, bytes[index] == UInt8(ascii: "["),
                bytes[index + 1] == UInt8(ascii: "V"), bytes[index + 2] == UInt8(ascii: ":")
            {
                let close =
                    find(bytes, UInt8(ascii: "]"), from: index + 3, to: line.end) ?? line.end
                if let name = firstToken(bytes, from: index + 3, to: close) { voices.insert(name) }
                index = close + 1
            }
        }
        if voices.isEmpty { voices.insert("1") }
        var counts = Dictionary(uniqueKeysWithValues: voices.map { ($0, 0) })
        /// A voice's bar so far: has it sound, and how many bars it closes (a "Z4" closes four).
        var open: [String: (sound: Bool, bars: Int)] = [:]
        func barState(_ voice: String) -> (sound: Bool, bars: Int) {
            open[voice] ?? (false, 1)
        }

        var voice = "1"
        var best: Cut?
        for line in lines {
            if let name = fieldName(bytes, line, UInt8(ascii: "V")) {
                voice = name
                continue
            }
            if isComment(bytes, line) { continue }
            var index = line.start
            while index < line.end {
                let c = bytes[index]
                if c == UInt8(ascii: "%") { break }
                if c == UInt8(ascii: "\"") {
                    index =
                        find(bytes, UInt8(ascii: "\""), from: index + 1, to: line.end).map {
                            $0 + 1
                        }
                        ?? line.end
                    continue
                }
                if c == UInt8(ascii: "["), index + 2 < line.end,
                    isLetter(bytes[index + 1]), bytes[index + 2] == UInt8(ascii: ":")
                {
                    let close =
                        find(bytes, UInt8(ascii: "]"), from: index + 1, to: line.end) ?? line.end
                    if bytes[index + 1] == UInt8(ascii: "V"),
                        let name = firstToken(bytes, from: index + 3, to: close)
                    {
                        voice = name
                    }
                    index = close + 1
                    continue
                }
                if let width = barWidth(bytes, at: index, to: line.end) {
                    index += width
                    let state = barState(voice)
                    if !state.sound { continue }
                    voices.insert(voice)
                    counts[voice, default: 0] += state.bars
                    open[voice] = (false, 1)
                    let kept = voices.map { counts[$0] ?? 0 }
                    // A voice past the bar: every place after this one keeps too much.
                    if (kept.max() ?? 0) > keep { return best }
                    let least = kept.min() ?? 0
                    if least >= 1 {
                        // A bar line that ends its line takes the line break with it.
                        let rest = bytes[index..<line.end].contains { !isSpace($0) }
                        let end = rest ? index : min(bytes.count, line.end + 1)
                        best = Cut(
                            prefix: String(decoding: bytes[0..<end], as: UTF8.self), bars: least)
                    }
                    continue
                }
                if let rest = barRest(bytes, at: index, to: line.end) {
                    var state = barState(voice)
                    state.sound = true
                    state.bars = max(1, rest.bars)
                    open[voice] = state
                    index += rest.width
                    continue
                }
                if isSound(c) {
                    var state = barState(voice)
                    state.sound = true
                    open[voice] = state
                }
                index += 1
            }
        }
        return best
    }

    /// The latest cut at or before `keep` bars, else the nearest one above it. A bar line where
    /// every voice has finished is not every bar — the engine writes its voices in blocks of four —
    /// so a score has no boundary at its first bars at all, and asking for one would redo nothing.
    public static func nearestCut(_ abc: String, keep: Int) -> Cut? {
        var bars = max(1, keep)
        while bars >= 1 {
            if let cut = cutBefore(abc, keep: bars) { return cut }
            bars -= 1
        }
        bars = max(1, keep) + 1
        while bars <= max(1, keep) + 64 {
            if let cut = cutBefore(abc, keep: bars) { return cut }
            bars += 1
        }
        return nil
    }

    // MARK: - Reading the text

    /// The body starts after the "K:" header line, as the engine reads it.
    private static func bodyStart(_ bytes: [UInt8]) -> Int? {
        for line in lineRanges(bytes, from: 0) {
            if line.end > line.start, bytes[line.start] == UInt8(ascii: "K"),
                line.start + 1 < line.end, bytes[line.start + 1] == UInt8(ascii: ":")
            {
                return min(bytes.count, line.end + 1)
            }
        }
        return nil
    }

    private static func lineRanges(_ bytes: [UInt8], from start: Int) -> [(start: Int, end: Int)] {
        var lines: [(start: Int, end: Int)] = []
        var index = start
        while index <= bytes.count {
            var end = index
            while end < bytes.count, bytes[end] != UInt8(ascii: "\n") { end += 1 }
            var trimmed = end
            if trimmed > index, bytes[trimmed - 1] == UInt8(ascii: "\r") { trimmed -= 1 }
            lines.append((index, trimmed))
            if end >= bytes.count { break }
            index = end + 1
        }
        return lines
    }

    /// `V:name …` as a field line, and the name after it.
    private static func fieldName(
        _ bytes: [UInt8], _ line: (start: Int, end: Int), _ field: UInt8
    ) -> String? {
        var index = line.start
        while index < line.end, isSpace(bytes[index]) { index += 1 }
        guard index + 1 < line.end, bytes[index] == field,
            bytes[index + 1] == UInt8(ascii: ":")
        else { return nil }
        return firstToken(bytes, from: index + 2, to: line.end)
    }

    private static func isComment(_ bytes: [UInt8], _ line: (start: Int, end: Int)) -> Bool {
        var index = line.start
        while index < line.end, isSpace(bytes[index]) { index += 1 }
        return index < line.end && bytes[index] == UInt8(ascii: "%")
    }

    private static func firstToken(_ bytes: [UInt8], from start: Int, to end: Int) -> String? {
        var index = start
        while index < end, isSpace(bytes[index]) { index += 1 }
        let begin = index
        while index < end, !isSpace(bytes[index]) { index += 1 }
        guard index > begin else { return nil }
        return String(decoding: bytes[begin..<index], as: UTF8.self)
    }

    private static func find(_ bytes: [UInt8], _ needle: UInt8, from: Int, to: Int) -> Int? {
        var index = max(0, from)
        while index < to {
            if bytes[index] == needle { return index }
            index += 1
        }
        return nil
    }

    /// A bar line: "|", "||", "|]", "|:", ":|".
    private static func barWidth(_ bytes: [UInt8], at index: Int, to end: Int) -> Int? {
        let c = bytes[index]
        if c == UInt8(ascii: ":") {
            return index + 1 < end && bytes[index + 1] == UInt8(ascii: "|") ? 2 : nil
        }
        guard c == UInt8(ascii: "|") else { return nil }
        guard index + 1 < end else { return 1 }
        let next = bytes[index + 1]
        let extends =
            next == UInt8(ascii: "|") || next == UInt8(ascii: "]") || next == UInt8(ascii: ":")
        return extends ? 2 : 1
    }

    /// A whole-bar rest: "Z", "X" and their count.
    private static func barRest(_ bytes: [UInt8], at index: Int, to end: Int) -> (
        width: Int, bars: Int
    )? {
        let c = bytes[index]
        guard c == UInt8(ascii: "Z") || c == UInt8(ascii: "X") else { return nil }
        var cursor = index + 1
        var digits = ""
        while cursor < end, bytes[cursor] >= UInt8(ascii: "0"), bytes[cursor] <= UInt8(ascii: "9") {
            digits.append(Character(UnicodeScalar(bytes[cursor])))
            cursor += 1
        }
        return (cursor - index, digits.isEmpty ? 1 : Int(digits) ?? 1)
    }

    private static func isSound(_ c: UInt8) -> Bool {
        (c >= UInt8(ascii: "A") && c <= UInt8(ascii: "G"))
            || (c >= UInt8(ascii: "a") && c <= UInt8(ascii: "g"))
            || c == UInt8(ascii: "z") || c == UInt8(ascii: "Z")
            || c == UInt8(ascii: "x") || c == UInt8(ascii: "X")
    }

    private static func isLetter(_ c: UInt8) -> Bool {
        (c >= UInt8(ascii: "A") && c <= UInt8(ascii: "Z"))
            || (c >= UInt8(ascii: "a") && c <= UInt8(ascii: "z"))
    }

    private static func isSpace(_ c: UInt8) -> Bool {
        c == 0x20 || c == 0x09
    }
}
