import Foundation

extension Score {
    /// Whole bars the score occupies, counting a partial bar as one.
    public var barCount: Int {
        let bar = max(1, ppq * 4)
        return max(1, Int(ceil(Double(extent) / Double(bar))))
    }

    /// The score cut to `bars`, dropping what starts after the cut and shortening what runs past it.
    public func trimmed(toBars bars: Int) -> Score {
        let limit = max(1, bars) * ppq * 4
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
        let limit = barCount * ppq * 4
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
