import MusicGenerateCore
import SwiftUI

/// The whole song in one strip: sections in colour, every track's notes as dashes, and a playhead.
///
/// The piano roll shows a page; this shows where that page sits in the song, so a click can jump
/// anywhere without scrolling there first.
struct SongOverviewStrip: View {
    let score: Score
    let sections: [SongSection]
    let player: ScorePlayer

    /// Bar the strip is told to go to.
    var seek: (Int) -> Void

    private let height: CGFloat = 26
    private let band: CGFloat = 6

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            let total = Double(max(score.extent, score.barTicks))
            Canvas { context, size in
                for section in sections {
                    let start = Double((section.startBar - 1) * score.barTicks) / total
                    let span = Double(max(1, section.bars) * score.barTicks) / total
                    let rect = CGRect(
                        x: start * width, y: 0, width: max(2, span * width), height: band)
                    context.fill(Path(rect), with: .color(hue(for: section.name)))
                }
                for track in score.tracks {
                    for note in track.notes {
                        let x = Double(note.start) / total * width
                        let w = max(1, Double(note.length) / total * width)
                        let y = band + 1 + Double(127 - note.pitch) / 127 * (size.height - band - 2)
                        context.fill(
                            Path(CGRect(x: x, y: y, width: w, height: 1.5)),
                            with: .color(A11y.secondary.opacity(0.8)))
                    }
                }
                let playhead = Double(player.position) / total * width
                context.fill(
                    Path(CGRect(x: playhead, y: 0, width: 1.5, height: size.height)),
                    with: .color(.accentColor))
            }
            .contentShape(Rectangle())
            .onTapGesture { point in
                let tick = Int(Double(point.x) / width * total)
                seek(max(1, tick / score.barTicks + 1))
            }
        }
        .frame(height: height)
        .background(Color.primary.opacity(0.04))
        .help(Loc.t("Click to jump to that bar"))
    }

    /// A section keeps one colour for as long as it keeps its name.
    private func hue(for name: String) -> Color {
        let palette: [Color] = [.blue, .purple, .pink, .orange, .green, .teal, .indigo]
        let seed = name.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        return palette[seed % palette.count].opacity(0.35)
    }
}
