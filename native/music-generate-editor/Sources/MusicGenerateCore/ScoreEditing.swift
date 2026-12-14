import Foundation

extension Score {
    /// The part that carries the words: the one named like a voice, as the lyrics row reads it.
    public var vocalTrack: Track? {
        tracks.first { $0.name.lowercased().contains("vocal") }
    }

    /// The score with its vocal melody taken out, so an engine handed this score plays it instead of
    /// singing a wordless vocalise over it. A score with no vocal part comes back as it is.
    public func silencingVocal() -> Score {
        guard let vocal = vocalTrack else { return self }
        var copy = self
        copy.tracks = tracks.map { track in
            guard track.id == vocal.id else { return track }
            var track = track
            track.notes = []
            return track
        }
        return copy
    }

    /// Whole bars the score occupies, counting a partial bar as one.
    public var barCount: Int {
        let bar = barTicks
        return max(1, Int(ceil(Double(extent) / Double(bar))))
    }

    /// The score cut to `bars`, dropping what starts after the cut and shortening what runs past it.
    public func trimmed(toBars bars: Int) -> Score {
        let limit = max(1, bars) * barTicks
        var copy = self
        copy.tracks = tracks.compactMap { track in
            var track = track
            track.notes = track.notes.compactMap { note in
                guard note.start < limit else { return nil }
                var note = note
                note.length = min(note.length, limit - note.start)
                return note.length > 0 ? note : nil
            }
            return track.notes.isEmpty ? nil : track
        }
        return copy
    }

    /// The score padded out to whole bars, so a loop of it repeats on the beat.
    public func paddedToWholeBars() -> Score {
        var copy = self
        let limit = barCount * barTicks
        // Extent is derived from the notes, so the pad is a silent note on a helper track that
        // `barCount` reads; the piano roll shows it as a muted marker.
        if extent < limit {
            copy.tracks.append(
                Track(
                    name: "Length", program: 0, isDrum: false,
                    notes: [
                        Note(pitch: 0, start: limit - 1, length: 1, velocity: 1)
                    ])
            )
        }
        return copy
    }

    /// Every note sorted by time, for the timeline readouts.
    public var noteCount: Int { tracks.reduce(0) { $0 + $1.notes.count } }
}

/// When the piano roll should turn the page while the music plays.
///
/// Scrolling on every tick makes the notes swim; never scrolling loses the playhead. So the grid
/// turns a page once the playhead has travelled `pageTicks` since the last turn, and a seek that
/// jumps further than a page turns it at once.
public enum PianoRollFollow {
    /// `playing` is what the clock is doing: a seek made while the music is paused has no ticks
    /// behind it, so the grid turns wherever the playhead went; during playback it waits for a page.
    public static func shouldTurn(
        from followed: Int, to position: Int, pageTicks: Double, playing: Bool = true
    ) -> Bool {
        guard pageTicks > 0 else { return false }
        if !playing { return position != followed }
        // A seek backwards or a jump past the page turns immediately; ordinary playback waits.
        let travelled = abs(Double(position - followed))
        return travelled >= pageTicks
    }
}

/// Playing notes in one key at a time: where the note lands and where the cursor goes next.
public enum StepInput {
    /// The note a key press writes, snapped to `grid` so played notes sit on the same beats as
    /// drawn ones.
    public static func note(pitch: Int, at cursor: Int, length: Int, grid: Int, velocity: Int = 96)
        -> Note
    {
        let start = grid > 0 ? (cursor / grid) * grid : cursor
        return Note(
            pitch: min(127, max(0, pitch)), start: max(0, start),
            length: max(grid > 0 ? grid : 15, length), velocity: velocity)
    }

    /// The cursor moves on by what was just written, so the next key press continues the line.
    public static func nextCursor(after note: Note, grid: Int) -> Int {
        let end = note.start + note.length
        guard grid > 0 else { return end }
        return ((end + grid - 1) / grid) * grid
    }

    /// The computer keys a melody is typed with: the piano rows of a keyboard, `a` the base pitch
    /// and `k` its octave. Returns nil for any other key, so typing a name is never a note.
    public static func keyPitch(for key: Character, base: Int) -> Int? {
        let steps: [Character: Int] = [
            "a": 0, "w": 1, "s": 2, "e": 3, "d": 4, "f": 5, "t": 6,
            "g": 7, "y": 8, "h": 9, "u": 10, "j": 11, "k": 12,
        ]
        guard let step = steps[Character(key.lowercased())] else { return nil }
        return min(127, max(0, base + step))
    }
}

/// A tempo written in a prompt ("warm synth, 126 BPM"): the style text is where people say it, so
/// the number in it is what the song is played at. Only a real tempo counts — 30…300 BPM — so a
/// year or a bar count in the same sentence is not mistaken for one.
public enum TempoText {
    public static func bpm(in text: String) -> Int? {
        let words = text.split { !$0.isLetter && !$0.isNumber && $0 != "." }
        for (index, word) in words.enumerated() {
            let lower = word.lowercased()
            let number: Substring?
            if lower == "bpm" {
                number = index > 0 ? words[index - 1] : nil
            } else if lower.hasSuffix("bpm") {
                number = word.dropLast(3)
            } else {
                continue
            }
            guard let number, let value = Double(number), (30...300).contains(value) else {
                continue
            }
            return Int(value.rounded())
        }
        return nil
    }
}
