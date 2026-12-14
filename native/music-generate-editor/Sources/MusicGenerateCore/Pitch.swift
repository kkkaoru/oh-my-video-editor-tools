import Foundation

/// Scientific pitch names as Logic Pro labels them: MIDI 60 is C4.
public enum Pitch {
    private static let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]

    public static func name(for pitch: Int) -> String {
        let clamped = min(127, max(0, pitch))
        return names[clamped % 12] + String(clamped / 12 - 1)
    }

    /// The octave line the piano roll prints in its gutter, e.g. "C4".
    public static func octaveLabel(for pitch: Int) -> String? {
        pitch % 12 == 0 ? name(for: pitch) : nil
    }
}

extension Note {
    public var name: String { Pitch.name(for: pitch) }

    /// "C4 · 1.2s" — what the inspector shows for the selected note.
    public func description(ppq: Int, tempo: Double) -> String {
        let beat = Double(start) / Double(ppq)
        let seconds = beat * 60.0 / max(1, tempo)
        return
            "\(name) · bar \(Int(beat / 4) + 1) beat \(String(format: "%.2f", beat.truncatingRemainder(dividingBy: 4) + 1)) · \(String(format: "%.2f", seconds))s"
    }
}
