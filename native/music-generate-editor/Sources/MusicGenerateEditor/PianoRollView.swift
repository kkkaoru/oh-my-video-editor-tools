import MusicGenerateCore
import SwiftUI

/// The editable note grid: time runs left to right, pitch bottom to top, one track at a time.
///
/// Every note carries its pitch name, so it is clear which note is which. The playhead is a
/// bright line that follows the sound; clicking the ruler seeks anywhere, the arrow keys rewind
/// and fast-forward, and the grid follows the playhead while it plays.
struct PianoRollView: View {
    @Binding var score: Score
    let trackID: UUID?
    @Binding var selectedNote: UUID?
    var player: ScorePlayer

    @State private var drag: DragState?
    @State private var zoom: CGFloat = 1.0
    @State private var follow = true

    private enum DragState {
        case move(id: UUID, originStart: Int, originPitch: Int, start: CGPoint)
        case resize(id: UUID, originLength: Int, start: CGPoint)
    }

    private let gutter: CGFloat = 44
    private let ruler: CGFloat = 16
    private let anchor = "playhead"

    private var track: Track? {
        score.tracks.first { $0.id == trackID }
    }

    private var ticksPerPixel: Double {
        480.0 / (26.0 * Double(zoom))
    }

    var body: some View {
        GeometryReader { geometry in
            let range = score.pitchRange
            let rows = range.count
            // Every pitch the track uses stays on screen, so the whole melody is readable.
            let row = max(5, min(16, (geometry.size.height - ruler) / CGFloat(max(1, rows))))
            let height = CGFloat(rows) * row
            let beats = max(8, Int(ceil(Double(score.extent) / Double(score.ppq))) + 8)
            let width = CGFloat(Double(beats * score.ppq) / ticksPerPixel)

            VStack(spacing: 0) {
                rulerBar(width: width, beats: beats)
                HStack(alignment: .top, spacing: 0) {
                    pitchGutter(rows: rows, range: range, row: row)
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal) {
                            ZStack(alignment: .topLeading) {
                                grid(
                                    width: width, height: height, rows: rows, range: range,
                                    beats: beats, row: row)
                                if let track {
                                    notes(track, range: range, row: row)
                                }
                                playhead(height: height)
                                    .id(anchor)
                            }
                            .frame(width: width, height: height, alignment: .topLeading)
                            .contentShape(Rectangle())
                            .gesture(doubleClickToAdd(range: range, row: row))
                            .simultaneousGesture(dragGesture(range: range, row: row))
                        }
                        .onChange(of: player.position) { _, _ in
                            guard follow, player.isPlaying else { return }
                            withAnimation(.linear(duration: 0.08)) {
                                proxy.scrollTo(anchor, anchor: UnitPoint(x: 0.5, y: 0))
                            }
                        }
                    }
                }
                .overlay(alignment: .topTrailing) { zoomControls }
                Spacer(minLength: 0)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .focusable()
        .onKeyPress(.leftArrow) {
            player.nudge(score.ppq / 4 * -1)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            player.nudge(score.ppq / 4)
            return .handled
        }
        .onDeleteCommand { deleteSelection() }
    }

    // MARK: Ruler and playhead

    /// Stretches the time axis so short notes become wide enough to carry their names.
    private var zoomControls: some View {
        HStack(spacing: 2) {
            Button {
                zoom = max(0.5, zoom / 1.5)
            } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .help("Show more of the song")
            Button {
                zoom = min(8, zoom * 1.5)
            } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .help("Widen the notes so their names fit")
            Button {
                follow.toggle()
            } label: {
                Image(systemName: follow ? "arrow.right.to.line" : "arrow.left.and.right")
            }
            .help(follow ? "The grid follows the playhead" : "The grid stays where you scroll")
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        .padding(6)
    }

    private func rulerBar(width: CGFloat, beats: Int) -> some View {
        Canvas { context, size in
            context.fill(
                Path(CGRect(origin: .zero, size: size)), with: .color(Color.primary.opacity(0.06)))
            for beat in 0...beats {
                let x = gutter + CGFloat(Double(beat * score.ppq) / ticksPerPixel)
                guard x <= size.width else { break }
                let isBar = beat % 4 == 0
                context.stroke(
                    Path {
                        $0.move(to: CGPoint(x: x, y: isBar ? 3 : 9))
                        $0.addLine(to: CGPoint(x: x, y: size.height))
                    },
                    with: .color(Color.primary.opacity(isBar ? 0.5 : 0.22)),
                    lineWidth: isBar ? 1 : 0.5
                )
                if isBar {
                    context.draw(
                        Text("\(beat / 4 + 1)").font(.system(size: 8)).foregroundStyle(.secondary),
                        at: CGPoint(x: x + 2, y: 8), anchor: .leading
                    )
                }
            }
            let x = gutter + CGFloat(Double(player.position) / ticksPerPixel)
            context.fill(
                Path(CGRect(x: x - 1, y: 0, width: 2, height: size.height)),
                with: .color(.accentColor))
        }
        .frame(height: ruler)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    player.seek(to: Int((value.location.x - gutter) * ticksPerPixel))
                }
        )
        .help("Click or drag to move the playhead")
    }

    private func playhead(height: CGFloat) -> some View {
        let x = gutter + CGFloat(Double(player.position) / ticksPerPixel)
        return Rectangle()
            .fill(Color.accentColor)
            .frame(width: 2, height: height)
            .shadow(color: .accentColor.opacity(0.7), radius: 4)
            .offset(x: x - 1)
    }

    // MARK: Layers

    private func pitchGutter(rows: Int, range: ClosedRange<Int>, row: CGFloat) -> some View {
        Canvas { context, size in
            for index in 0..<rows {
                let pitch = range.upperBound - index
                let y = CGFloat(index) * row
                let isBlack = [1, 3, 6, 8, 10].contains(((pitch % 12) + 12) % 12)
                context.fill(
                    Path(CGRect(x: 0, y: y, width: size.width, height: row)),
                    with: .color(
                        isBlack ? Color.primary.opacity(0.11) : Color.primary.opacity(0.04))
                )
                if row >= 7 {
                    context.draw(
                        Text(Pitch.name(for: pitch))
                            .font(.system(size: 8, weight: isBlack ? .regular : .semibold))
                            .foregroundStyle(.secondary),
                        at: CGPoint(x: size.width - 4, y: y + row / 2), anchor: .trailing
                    )
                }
            }
        }
        .frame(width: gutter, height: CGFloat(rows) * row)
    }

    private func grid(
        width: CGFloat, height: CGFloat, rows: Int,
        range: ClosedRange<Int>, beats: Int, row: CGFloat
    ) -> some View {
        Canvas { context, _ in
            for index in 0..<rows {
                let pitch = range.upperBound - index
                let y = CGFloat(index) * row
                let isBlack = [1, 3, 6, 8, 10].contains(((pitch % 12) + 12) % 12)
                context.fill(
                    Path(CGRect(x: gutter, y: y, width: width - gutter, height: row)),
                    with: .color(
                        isBlack ? Color.primary.opacity(0.07) : Color.primary.opacity(0.02))
                )
            }
            for beat in 0...beats {
                let x = gutter + CGFloat(Double(beat * score.ppq) / ticksPerPixel)
                let isBar = beat % 4 == 0
                context.stroke(
                    Path {
                        $0.move(to: CGPoint(x: x, y: 0))
                        $0.addLine(to: CGPoint(x: x, y: height))
                    },
                    with: .color(Color.primary.opacity(isBar ? 0.30 : 0.10)),
                    lineWidth: isBar ? 1 : 0.5
                )
            }
        }
        .frame(width: width, height: height)
    }

    private func notes(_ track: Track, range: ClosedRange<Int>, row: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(track.notes) { note in
                let rect = frame(for: note, range: range, row: row)
                let sounding =
                    player.isPlaying && player.position >= note.start && player.position < note.end
                RoundedRectangle(cornerRadius: 2)
                    .fill(color(for: note, selected: note.id == selectedNote, sounding: sounding))
                    .frame(width: max(3, rect.width), height: max(3, row - 1))
                    .overlay(alignment: .leading) {
                        if rect.width > 22, row >= 8 {
                            Text(note.name)
                                .font(.system(size: 8, weight: .medium, design: .rounded))
                                .foregroundStyle(.white.opacity(0.92))
                                .padding(.leading, 3)
                                .lineLimit(1)
                        }
                    }
                    .overlay(alignment: .trailing) {
                        Rectangle().fill(.white.opacity(0.25)).frame(width: 3)
                    }
                    .offset(x: rect.minX, y: rect.minY)
                    .onTapGesture { selectedNote = note.id }
            }
        }
    }

    private func color(for note: Note, selected: Bool, sounding: Bool) -> Color {
        if selected { return .accentColor }
        let hue = Double(((note.pitch % 12) + 12) % 12) / 12.0
        return Color(hue: hue, saturation: sounding ? 0.9 : 0.6, brightness: sounding ? 1.0 : 0.85)
    }

    private func frame(for note: Note, range: ClosedRange<Int>, row: CGFloat) -> CGRect {
        let x = gutter + CGFloat(Double(note.start) / ticksPerPixel)
        let w = CGFloat(Double(note.length) / ticksPerPixel)
        let index = range.upperBound - min(max(note.pitch, range.lowerBound), range.upperBound)
        return CGRect(x: x, y: CGFloat(index) * row, width: w, height: row)
    }

    // MARK: Gestures

    private func dragGesture(range: ClosedRange<Int>, row: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                guard let track,
                    let noteID = noteID(at: value.startLocation, in: track, range: range, row: row),
                    let note = track.notes.first(where: { $0.id == noteID })
                else { return }
                if drag == nil {
                    selectedNote = noteID
                    let resizing =
                        frame(for: note, range: range, row: row).maxX - value.startLocation.x < 6
                    drag =
                        resizing
                        ? .resize(id: noteID, originLength: note.length, start: value.startLocation)
                        : .move(
                            id: noteID, originStart: note.start, originPitch: note.pitch,
                            start: value.startLocation)
                }
                switch drag {
                case .move(let id, let originStart, let originPitch, let start):
                    let dTicks = Int((value.location.x - start.x) * ticksPerPixel)
                    let dRows = Int(((value.location.y - start.y) / row).rounded())
                    mutateNote(id) { note in
                        note.start = max(0, snap(originStart + dTicks))
                        note.pitch = min(127, max(0, originPitch - dRows))
                    }
                case .resize(let id, let originLength, let start):
                    let dTicks = Int((value.location.x - start.x) * ticksPerPixel)
                    mutateNote(id) { note in
                        note.length = max(15, snap(originLength + dTicks))
                    }
                case nil:
                    break
                }
            }
            .onEnded { _ in drag = nil }
    }

    private func doubleClickToAdd(range: ClosedRange<Int>, row: CGFloat) -> some Gesture {
        SpatialTapGesture(count: 2)
            .onEnded { value in
                guard let track, trackID != nil else { return }
                let point = value.location
                guard point.x > gutter else { return }
                if noteID(at: point, in: track, range: range, row: row) != nil { return }
                let tick = snap(Int((point.x - gutter) * ticksPerPixel))
                let index = Int(point.y / row)
                let pitch = min(range.upperBound, max(range.lowerBound, range.upperBound - index))
                let note = Note(pitch: pitch, start: tick, length: score.ppq / 4)
                mutateTrack { $0.notes.append(note) }
                selectedNote = note.id
            }
    }

    // MARK: Helpers

    private func noteID(at point: CGPoint, in track: Track, range: ClosedRange<Int>, row: CGFloat)
        -> UUID?
    {
        guard point.x > gutter else { return nil }
        return track.notes.last {
            frame(for: $0, range: range, row: row).insetBy(dx: -2, dy: 0).contains(point)
        }?.id
    }

    private func snap(_ ticks: Int) -> Int {
        let step = max(1, score.ppq / 4)
        return Int((Double(ticks) / Double(step)).rounded()) * step
    }

    private func mutateTrack(_ body: (inout Track) -> Void) {
        guard let trackID, let index = score.tracks.firstIndex(where: { $0.id == trackID }) else {
            return
        }
        body(&score.tracks[index])
    }

    private func mutateNote(_ id: UUID, _ body: (inout Note) -> Void) {
        mutateTrack { track in
            guard let index = track.notes.firstIndex(where: { $0.id == id }) else { return }
            body(&track.notes[index])
        }
    }

    private func deleteSelection() {
        guard let selectedNote else { return }
        mutateTrack { $0.notes.removeAll { $0.id == selectedNote } }
        self.selectedNote = nil
    }
}
