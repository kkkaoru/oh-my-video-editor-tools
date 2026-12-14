import Foundation

/// Standard MIDI File (format 1) reading and writing, enough for the files MuScriptor
/// produces and for handing the edited score to Logic Pro or Final Cut Pro.
public enum MidiFile {
    public enum Failure: Error, CustomStringConvertible {
        case notMidi
        case truncated
        case unsupported(String)

        public var description: String {
            switch self {
            case .notMidi: "not a Standard MIDI File"
            case .truncated: "MIDI file ends inside a chunk"
            case .unsupported(let what): "unsupported MIDI feature: \(what)"
            }
        }
    }

    // MARK: Writing

    public static func encode(_ score: Score) -> Data {
        var out = Data()
        let ppq = score.ppq
        var tracks: [Data] = [tempoTrack(score)]

        // MuScriptor leaves a drum track as channel 9; every other track gets its own channel.
        var channel = 0
        for track in score.tracks {
            let ch = track.isDrum ? 9 : channel
            if !track.isDrum { channel = channel == 8 ? 10 : min(15, channel + 1) }
            tracks.append(trackChunk(track, channel: ch, ppq: ppq))
        }

        out.append(contentsOf: Array("MThd".utf8))
        out.append(bigEndian: UInt32(6))
        out.append(bigEndian: UInt16(1))
        out.append(bigEndian: UInt16(tracks.count))
        out.append(bigEndian: UInt16(ppq))
        for chunk in tracks {
            out.append(contentsOf: Array("MTrk".utf8))
            out.append(bigEndian: UInt32(chunk.count))
            out.append(chunk)
        }
        return out
    }

    private static func tempoTrack(_ score: Score) -> Data {
        var body = Data()
        let microseconds = Int(60_000_000.0 / max(1, score.tempoBPM))
        body.append(variableLength: 0)
        body.append(contentsOf: [0xFF, 0x51, 0x03])
        body.append(contentsOf: [
            UInt8((microseconds >> 16) & 0xFF), UInt8((microseconds >> 8) & 0xFF),
            UInt8(microseconds & 0xFF),
        ])
        body.append(variableLength: 0)
        body.append(contentsOf: [0xFF, 0x2F, 0x00])
        return body
    }

    private static func trackChunk(_ track: Track, channel: Int, ppq: Int) -> Data {
        var events: [(tick: Int, order: Int, bytes: [UInt8])] = []
        let name = Array(track.name.utf8.prefix(200))
        events.append((0, 0, [0xFF, 0x03, UInt8(name.count)] + name))
        events.append((0, 1, [0xC0 | UInt8(channel), UInt8(clamping: track.program)]))
        for note in track.notes {
            let on: [UInt8] = [
                0x90 | UInt8(channel), UInt8(clamping: note.pitch), UInt8(clamping: note.velocity),
            ]
            let off: [UInt8] = [0x80 | UInt8(channel), UInt8(clamping: note.pitch), 0x40]
            events.append((max(0, note.start), 2, on))
            events.append((max(note.start + 1, note.end), 1, off))
        }
        events.sort { ($0.tick, $0.order) < ($1.tick, $1.order) }

        var body = Data()
        var previous = 0
        for event in events {
            body.append(variableLength: event.tick - previous)
            previous = event.tick
            body.append(contentsOf: event.bytes)
        }
        body.append(variableLength: 0)
        body.append(contentsOf: [0xFF, 0x2F, 0x00])
        return body
    }

    // MARK: Reading

    public static func decode(_ data: Data) throws -> Score {
        let bytes = [UInt8](data)
        guard bytes.count >= 14, Array(bytes[0..<4]) == Array("MThd".utf8) else {
            throw Failure.notMidi
        }
        // The header chunk's length is at byte 4; the chunks start after 8 + that length.
        let headerLength = Int(try readUInt32(bytes, at: 4))
        var cursor = 8 + headerLength
        let trackCount = Int(try readUInt16(bytes, at: 10))
        let ppq = Int(try readUInt16(bytes, at: 12))
        guard ppq > 0 else { throw Failure.unsupported("SMPTE time division") }

        var tempo = 120.0
        var tracks: [Track] = []
        for _ in 0..<trackCount {
            guard cursor + 8 <= bytes.count, Array(bytes[cursor..<cursor + 4]) == Array("MTrk".utf8)
            else {
                throw Failure.truncated
            }
            let length = Int(try readUInt32(bytes, at: cursor + 4))
            let start = cursor + 8
            guard start + length <= bytes.count else { throw Failure.truncated }
            let (track, foundTempo) = try parseTrack(bytes, from: start, to: start + length)
            if let foundTempo { tempo = foundTempo }
            if let track { tracks.append(track) }
            cursor = start + length
        }
        return Score(ppq: ppq, tempoBPM: tempo, tracks: tracks)
    }

    private static func parseTrack(
        _ bytes: [UInt8], from start: Int, to end: Int
    ) throws -> (Track?, Double?) {
        var index = start
        var tick = 0
        var runningStatus: UInt8 = 0
        var name = ""
        var program = 0
        var channel = 0
        var tempo: Double?
        var open: [Int: (start: Int, velocity: Int)] = [:]
        var notes: [Note] = []
        var sawNote = false

        func close(pitch: Int, at tick: Int) {
            guard let note = open.removeValue(forKey: pitch) else { return }
            notes.append(
                Note(
                    pitch: pitch, start: note.start, length: max(1, tick - note.start),
                    velocity: note.velocity))
        }

        while index < end {
            let delta = try readVariableLength(bytes, &index, end: end)
            tick += delta
            guard index < end else { throw Failure.truncated }
            var status = bytes[index]
            if status < 0x80 {
                guard runningStatus != 0 else {
                    throw Failure.unsupported("data byte without status")
                }
                status = runningStatus
            } else {
                index += 1
                runningStatus = status
            }

            switch status & 0xF0 {
            case 0x80, 0x90:
                guard index + 2 <= end else { throw Failure.truncated }
                let pitch = Int(bytes[index])
                let velocity = Int(bytes[index + 1])
                index += 2
                if status & 0xF0 == 0x90, velocity > 0 {
                    channel = Int(status & 0x0F)
                    sawNote = true
                    open[pitch] = (tick, velocity)
                } else {
                    close(pitch: pitch, at: tick)
                }
            case 0xA0, 0xB0, 0xE0:
                guard index + 2 <= end else { throw Failure.truncated }
                index += 2
            case 0xC0:
                guard index + 1 <= end else { throw Failure.truncated }
                program = Int(bytes[index])
                channel = Int(status & 0x0F)
                index += 1
            case 0xD0:
                index += 1
            case 0xF0:
                if status == 0xFF {
                    guard index + 1 <= end else { throw Failure.truncated }
                    let kind = bytes[index]
                    index += 1
                    let length = try readVariableLength(bytes, &index, end: end)
                    guard index + length <= end else { throw Failure.truncated }
                    if kind == 0x51, length == 3 {
                        let microseconds =
                            (Int(bytes[index]) << 16) | (Int(bytes[index + 1]) << 8)
                            | Int(bytes[index + 2])
                        if microseconds > 0 { tempo = 60_000_000.0 / Double(microseconds) }
                    } else if kind == 0x03 {
                        name = String(decoding: bytes[index..<index + length], as: UTF8.self)
                    }
                    index += length
                } else if status == 0xF0 || status == 0xF7 {
                    let length = try readVariableLength(bytes, &index, end: end)
                    index += length
                } else {
                    index += 2
                }
            default:
                throw Failure.unsupported(String(format: "status 0x%02X", status))
            }
        }
        // A note left open at the end of the track still sounds: close it on the last tick.
        for pitch in Array(open.keys) { close(pitch: pitch, at: tick) }
        guard sawNote else { return (nil, tempo) }
        notes.sort { ($0.start, $0.pitch) < ($1.start, $1.pitch) }
        let isDrum = channel == 9
        let label = name.isEmpty ? (isDrum ? "Drums" : "Track \(channel + 1)") : name
        return (Track(name: label, program: program, isDrum: isDrum, notes: notes), tempo)
    }

    private static func readUInt16(_ bytes: [UInt8], at index: Int) throws -> UInt16 {
        guard index + 2 <= bytes.count else { throw Failure.truncated }
        return UInt16(bytes[index]) << 8 | UInt16(bytes[index + 1])
    }

    private static func readUInt32(_ bytes: [UInt8], at index: Int) throws -> UInt32 {
        guard index + 4 <= bytes.count else { throw Failure.truncated }
        return UInt32(bytes[index]) << 24 | UInt32(bytes[index + 1]) << 16
            | UInt32(bytes[index + 2]) << 8 | UInt32(bytes[index + 3])
    }

    private static func readVariableLength(_ bytes: [UInt8], _ index: inout Int, end: Int) throws
        -> Int
    {
        var value = 0
        for _ in 0..<4 {
            guard index < end else { throw Failure.truncated }
            let byte = bytes[index]
            index += 1
            value = (value << 7) | Int(byte & 0x7F)
            if byte & 0x80 == 0 { return value }
        }
        throw Failure.unsupported("variable-length quantity longer than 4 bytes")
    }
}

extension Data {
    fileprivate mutating func append(bigEndian value: UInt16) {
        append(contentsOf: [UInt8(value >> 8), UInt8(value & 0xFF)])
    }

    fileprivate mutating func append(bigEndian value: UInt32) {
        append(contentsOf: [
            UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF),
        ])
    }

    fileprivate mutating func append(variableLength value: Int) {
        var buffer = [UInt8(value & 0x7F)]
        var rest = value >> 7
        while rest > 0 {
            buffer.insert(UInt8((rest & 0x7F) | 0x80), at: 0)
            rest >>= 7
        }
        append(contentsOf: buffer)
    }
}
