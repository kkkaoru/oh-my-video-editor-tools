/// What the piano roll says under the grid about where the mouse is.
///
/// Bars and beats are one-based the way a musician counts them, and a beat may be fractional so a
/// sixteenth still reads as a place: bar 2, beat 3.5.
public enum RollReadout {
    public static func describe(tick: Int, pitch: Int, ppq: Int, beatsPerBar: Int = 4) -> String {
        let ppq = max(1, ppq)
        let barTicks = ppq * max(1, min(16, beatsPerBar))
        let tick = max(0, tick)
        let bar = tick / barTicks + 1
        let inBar = tick % barTicks
        let beat = Double(inBar) / Double(ppq) + 1
        let spelled =
            beat == beat.rounded()
            ? String(Int(beat))
            : String(format: "%.2f", beat).replacingOccurrences(
                of: "0$", with: "", options: .regularExpression)
        return "bar \(bar) · beat \(spelled) · \(Pitch.name(for: min(127, max(0, pitch))))"
    }
}
