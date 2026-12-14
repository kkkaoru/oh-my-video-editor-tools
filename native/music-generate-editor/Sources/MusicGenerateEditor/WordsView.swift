import MusicGenerateCore
import SwiftUI

/// The melody over the words: one row per sung line, its notes as joined dots with the syllables
/// under them. It is the same score as the piano roll, read the way a singer reads it.
struct WordsView: View {
    let score: Score
    let lyrics: String
    let sections: [SongSection]
    let trackID: UUID?
    var onSeek: (Int) -> Void

    private var lines: [LyricsMap.Line] {
        LyricsMap.lines(score: score, lyrics: lyrics, sections: sections, vocalTrackID: trackID)
    }

    var body: some View {
        let lines = lines
        if lines.isEmpty {
            ContentUnavailableView {
                Label(Loc.t("No words yet"), systemImage: "text.alignleft")
            } description: {
                Text(Loc.t("Write the lyrics and each line appears over the notes it is sung on."))
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text(
                        Loc.t(
                            "The syllables under the dots are the editor's guess: one per note, in order."
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(A11y.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    ForEach(heads(lines), id: \.name) { head in
                        Text(head.name)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(A11y.secondary)
                            .padding(.horizontal, 14)
                            .padding(.top, 10)
                        ForEach(head.lines) { line in
                            row(line, range: range(head.lines))
                        }
                    }
                }
                .padding(.bottom, 12)
            }
        }
    }

    /// The lines grouped under the section they fall in, in score order.
    private func heads(_ lines: [LyricsMap.Line]) -> [(name: String, lines: [LyricsMap.Line])] {
        var out: [(name: String, lines: [LyricsMap.Line])] = []
        for line in lines {
            let name = line.section.isEmpty ? Loc.t("Whole song") : line.section
            if out.last?.name == name {
                out[out.count - 1].lines.append(line)
            } else {
                out.append((name, [line]))
            }
        }
        return out
    }

    /// A pitch window wide enough for the section's dots, at least an octave so small moves read.
    private func range(_ lines: [LyricsMap.Line]) -> ClosedRange<Int> {
        let pitches = lines.flatMap(\.pitches)
        guard let low = pitches.min(), let high = pitches.max() else { return 60...72 }
        var lo = low - 2
        var hi = high + 2
        if hi - lo < 12 {
            let middle = (hi + lo) / 2
            lo = middle - 6
            hi = lo + 12
        }
        return lo...hi
    }

    private func row(_ line: LyricsMap.Line, range: ClosedRange<Int>) -> some View {
        Button {
            onSeek(line.start)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Canvas { context, size in
                    let pitches = line.pitches
                    guard !pitches.isEmpty else { return }
                    let span = Double(range.upperBound - range.lowerBound)
                    let step = size.width / CGFloat(max(1, pitches.count))
                    let points = pitches.enumerated().map { index, pitch in
                        CGPoint(
                            x: step * (CGFloat(index) + 0.5),
                            y: size.height
                                * (1 - CGFloat(Double(pitch - range.lowerBound) / max(1, span))))
                    }
                    var path = Path()
                    path.addLines(points)
                    context.stroke(
                        path, with: .color(A11y.secondary.opacity(0.5)), lineWidth: 1)
                    for point in points {
                        context.fill(
                            Path(
                                ellipseIn: CGRect(
                                    x: point.x - 3, y: point.y - 3, width: 6, height: 6)),
                            with: .color(A11y.accent))
                    }
                }
                .frame(height: 46)
                Text(line.syllables.isEmpty ? line.text : line.syllables.joined(separator: " "))
                    .font(.caption)
                    .foregroundStyle(line.isShort ? A11y.warning : Color.primary)
                    .lineLimit(1)
                    .padding(.leading, 2)
                if line.isShort {
                    Text(
                        Loc.t("This line has more syllables than notes, so some will be dropped.")
                    )
                    .font(.caption2)
                    .foregroundStyle(A11y.warning)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Loc.t("Click to play from this line"))
    }
}
