import Foundation

/// Operating on several notes at once. The piano roll keeps only a set of ids, so every bulk edit
/// is a plain function over the track and can be checked without a window.
public enum NoteSelection {
    /// Moves the chosen notes by semitones, refusing the ones that would leave the MIDI range
    /// instead of clamping them into an unasked-for pitch.
    public static func transpose(_ track: Track, ids: Set<UUID>, semitones: Int) -> Track {
        changing(track, ids) { note in
            let pitch = note.pitch + semitones
            guard (0...127).contains(pitch) else { return }
            note.pitch = pitch
        }
    }

    /// Gives every chosen note the same length.
    public static func setLength(_ track: Track, ids: Set<UUID>, ticks: Int) -> Track {
        changing(track, ids) { $0.length = max(1, ticks) }
    }

    /// How hard the chosen notes are played. MIDI keeps 1...127: zero is a note-off, not a soft note.
    public static func setVelocity(_ track: Track, ids: Set<UUID>, velocity: Int) -> Track {
        let level = min(127, max(1, velocity))
        return changing(track, ids) { $0.velocity = level }
    }

    /// Pulls the chosen notes' starts onto the grid, so a played-in line lines up with the bars.
    public static func quantize(_ track: Track, ids: Set<UUID>, grid: Int) -> Track {
        let step = max(1, grid)
        return changing(track, ids) { note in
            note.start = Int((Double(note.start) / Double(step)).rounded()) * step
        }
    }

    public static func removing(_ track: Track, ids: Set<UUID>) -> Track {
        var copy = track
        copy.notes.removeAll { ids.contains($0.id) }
        return copy
    }

    /// Copies the chosen notes straight after the last of them, and returns the new ids so the
    /// selection follows the copies.
    public static func duplicate(_ track: Track, ids: Set<UUID>) -> (track: Track, ids: Set<UUID>) {
        let chosen = track.notes.filter { ids.contains($0.id) }
        guard !chosen.isEmpty else { return (track, []) }
        let end = chosen.map { $0.start + $0.length }.max() ?? 0
        let origin = chosen.map(\.start).min() ?? 0
        var copy = track
        var fresh: Set<UUID> = []
        for note in chosen {
            var moved = note
            moved.id = UUID()
            moved.start = end + (note.start - origin)
            copy.notes.append(moved)
            fresh.insert(moved.id)
        }
        return (copy, fresh)
    }

    /// The chosen notes as they sit, left to right, so they can be put down again elsewhere.
    public static func copying(_ track: Track, ids: Set<UUID>) -> [Note] {
        track.notes.filter { ids.contains($0.id) }.sorted { $0.start < $1.start }
    }

    /// Puts copied notes down so the first of them lands on `tick`, with fresh ids; nothing is
    /// pushed before the start of the song.
    public static func pasting(_ notes: [Note], into track: Track, at tick: Int) -> (
        track: Track, ids: Set<UUID>
    ) {
        guard let origin = notes.map(\.start).min() else { return (track, []) }
        let shift = max(0, tick) - origin
        var copy = track
        var fresh: Set<UUID> = []
        for note in notes {
            var moved = note
            moved.id = UUID()
            moved.start = max(0, note.start + shift)
            copy.notes.append(moved)
            fresh.insert(moved.id)
        }
        return (copy, fresh)
    }

    private static func changing(
        _ track: Track, _ ids: Set<UUID>, _ body: (inout Note) -> Void
    ) -> Track {
        var copy = track
        for index in copy.notes.indices where ids.contains(copy.notes[index].id) {
            body(&copy.notes[index])
        }
        return copy
    }
}

extension Score {
    /// A whole imported file moved by octaves, so a transcription sung an octave off lands where
    /// the singer sings. Pitches are clamped rather than dropped: losing notes silently is worse
    /// than a visible note at the edge of the range.
    public func movedByOctaves(_ octaves: Int) -> Score {
        guard octaves != 0 else { return self }
        var copy = self
        copy.tracks = tracks.map { track in
            var track = track
            for index in track.notes.indices {
                track.notes[index].pitch = min(127, max(0, track.notes[index].pitch + octaves * 12))
            }
            return track
        }
        return copy
    }

    /// The same notes read at another tempo — a transcription often says 120 whatever the song is.
    public func withTempo(_ bpm: Int) -> Score {
        var copy = self
        copy.tempoBPM = min(400, max(20, Double(bpm)))
        return copy
    }
}
