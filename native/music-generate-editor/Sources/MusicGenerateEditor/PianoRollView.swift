import AppKit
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
    /// The words the song will sing, laid under the melody as a guess at which note each syllable lands on.
    var lyrics: String = ""
    var sections: [SongSection] = []

    /// Every note being worked on. Shift-click adds one, so a chord or a whole bar moves together.
    @State private var selection: Set<UUID> = []
    /// Notes taken with ⌘C, waiting to be put down at the playhead with ⌘V.
    @State private var clipboard: [Note] = []
    @State private var drag: DragState?
    @State private var zoom: CGFloat = 1.0
    /// Remembered between launches: some people want the grid to move with the music, others want
    /// it to stay where they left it.
    @AppStorage("pianoRollFollowsPlayhead") private var follow = true
    /// Where the grid was last scrolled to, so following moves a page at a time instead of
    /// fighting a manual scroll on every tick.
    @State private var followedPosition = -1
    /// What a click on the grid does. Kept between launches, because the tool in use is a habit.
    @AppStorage("pianoRollTool") private var tool = NoteTool.select
    /// The on-screen keys, for typing a line in with the mouse instead of drawing it.
    @AppStorage("pianoRollKeys") private var showKeys = false
    @State private var octave = 4
    /// Where the mouse is over the grid, so the status row can name the bar, beat and note there.
    @State private var showKeysHelp = false
    @State private var showNotesHelp = false
    @State private var hoverTick: Int?
    @State private var hoverPitch: Int?

    private enum DragState {
        case move(id: UUID, originStart: Int, originPitch: Int, start: CGPoint)
        case resize(id: UUID, originLength: Int, start: CGPoint)
    }

    private let gutter: CGFloat = 44
    private let ruler: CGFloat = 30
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
                HStack(alignment: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        Color.clear.frame(width: gutter, height: ruler)
                        pitchGutter(rows: rows, range: range, row: row)
                    }
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal) {
                            // The ruler scrolls with the grid: a ruler that stays put while the
                            // bars move underneath it names the wrong bar.
                            VStack(spacing: 0) {
                                rulerBar(width: width, beats: beats)
                                ZStack(alignment: .topLeading) {
                                    grid(
                                        width: width, height: height, rows: rows, range: range,
                                        beats: beats, row: row)
                                    if let track {
                                        notes(track, range: range, row: row)
                                    }
                                    playhead(height: height)
                                }
                                .frame(width: width, height: height, alignment: .topLeading)
                                .contentShape(Rectangle())
                                .onContinuousHover { phase in
                                    switch phase {
                                    case .active(let point):
                                        hoverTick = max(0, Int((point.x - gutter) * ticksPerPixel))
                                        let index = Int(point.y / row)
                                        hoverPitch = min(
                                            range.upperBound,
                                            max(range.lowerBound, range.upperBound - index))
                                    case .ended:
                                        hoverTick = nil
                                        hoverPitch = nil
                                    }
                                }
                                .gesture(doubleClickToAdd(range: range, row: row))
                                .simultaneousGesture(singleClick(range: range, row: row))
                                .simultaneousGesture(dragGesture(range: range, row: row))
                                lyricsRow(width: width)
                            }
                        }
                        .onChange(of: player.position) { _, position in
                            // A seek is followed whether or not the music is running, so the grid
                            // never sits on a stale page after the playhead was moved.
                            guard follow else { return }
                            // Move only once the playhead has travelled half a screen: a scroll per
                            // tick makes the notes swim, and a half screen still keeps the playhead
                            // in view because it is centred when the page turns.
                            let page = Double(geometry.size.width - gutter) / 2 * ticksPerPixel
                            guard
                                PianoRollFollow.shouldTurn(
                                    from: followedPosition, to: position, pageTicks: page,
                                    playing: player.isPlaying)
                            else { return }
                            followedPosition = position
                            withAnimation(.easeOut(duration: 0.12)) {
                                proxy.scrollTo(anchor, anchor: UnitPoint(x: 0.5, y: 0))
                            }
                        }
                    }
                }
                .overlay(alignment: .topTrailing) { zoomControls }
                .overlay(alignment: .bottom) {
                    if selection.count > 1 {
                        selectionBar
                    } else if let note = selectedNote.flatMap({ id in
                        track?.notes.first { $0.id == id }
                    }) {
                        noteBar(note)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if showKeys { keys }
                }
                statusRow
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
        .onKeyPress(.space) {
            player.toggle()
            return .handled
        }
        .onKeyPress(.home) {
            player.seek(to: 0)
            return .handled
        }
        .onKeyPress(keys: ["c", "v"], phases: .down) { press in
            guard press.modifiers.contains(.command) else { return .ignored }
            if press.key == "c" { copySelection() } else { pasteClipboard() }
            return .handled
        }
        // One letter handler for both jobs: with the keys open the piano row wins, so a melody is
        // typed; with them shut the same letters pick tools and quantize.
        .onKeyPress(characters: .alphanumerics) { press in
            guard let character = press.characters.first else { return .ignored }
            if showKeys, let pitch = StepInput.keyPitch(for: character, base: (octave + 1) * 12) {
                write(pitch)
                return .handled
            }
            guard let command = EditorCommand.command(for: character) else { return .ignored }
            run(command)
            return .handled
        }
        .onDeleteCommand { deleteSelection() }
        .sheet(isPresented: $showNotesHelp) { NotesHelpView() }
    }

    /// The same bar for a group: what a chord or a phrase needs, not one note at a time.
    private var selectionBar: some View {
        HStack(spacing: 6) {
            Text("\(selection.count) notes")
                .font(.caption)
                .monospacedDigit()
            Divider().frame(height: 14)
            Button {
                bulk { NoteSelection.transpose($0, ids: selection, semitones: -1) }
            } label: {
                Image(systemName: "minus")
            }
            .help(Loc.t("One semitone down"))
            Button {
                bulk { NoteSelection.transpose($0, ids: selection, semitones: 1) }
            } label: {
                Image(systemName: "plus")
            }
            .help(Loc.t("One semitone up"))
            Button {
                bulk { NoteSelection.transpose($0, ids: selection, semitones: -12) }
            } label: {
                Text("−8ve")
            }
            Button {
                bulk { NoteSelection.transpose($0, ids: selection, semitones: 12) }
            } label: {
                Text("+8ve")
            }
            Menu(Loc.t("Length")) {
                ForEach(
                    [score.ppq / 8, score.ppq / 4, score.ppq / 2, score.ppq, score.ppq * 2],
                    id: \.self
                ) { ticks in
                    Button("\(ticks) ticks") {
                        bulk { NoteSelection.setLength($0, ids: selection, ticks: ticks) }
                    }
                }
            }
            .frame(width: 92)
            velocityMenu(current: nil) { level in
                bulk { NoteSelection.setVelocity($0, ids: selection, velocity: level) }
            }
            Button(Loc.t("Quantize")) {
                bulk { NoteSelection.quantize($0, ids: selection, grid: score.ppq / 4) }
            }
            .help(Loc.t("Line the starts up on the beat grid"))
            Button(Loc.t("Duplicate")) {
                mutateTrack { track in
                    let result = NoteSelection.duplicate(track, ids: selection)
                    track = result.track
                    selection = result.ids
                }
            }
            Button(Loc.t("Copy")) { copySelection() }
                .disabled(selection.isEmpty)
                .help(Loc.t("Copy the chosen notes"))
            Button(Loc.t("Paste")) { pasteClipboard() }
                .disabled(clipboard.isEmpty)
                .help(Loc.t("Paste at the playhead"))
            Button(role: .destructive) {
                deleteSelection()
            } label: {
                Image(systemName: "trash")
            }
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .padding(8)
    }

    /// The cheat sheet: every key the grid answers to, read from the same table the handler uses.
    private var keysHelp: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(Loc.t("Which key does what")).font(.headline)
            ForEach(EditorCommand.allCases, id: \.key) { command in
                keyRow(command)
            }
            Divider()
            Text(Loc.t("A W S E D F T G Y H U J K type notes at the playhead"))
                .font(.caption)
                .foregroundStyle(A11y.secondary)
            Text(Loc.t("← → move the playhead, ⌫ deletes the chosen notes"))
                .font(.caption)
                .foregroundStyle(A11y.secondary)
        }
        .padding(12)
        .frame(width: 320, alignment: .leading)
    }

    private func keyRow(_ command: EditorCommand) -> some View {
        HStack(spacing: 8) {
            Text(command.key)
                .font(.caption.monospaced())
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.primary.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                .frame(width: 62, alignment: .leading)
            Text(Loc.t(command.label))
                .font(.callout)
        }
    }

    /// The letter keys, on the same paths the buttons take.
    private func run(_ command: EditorCommand) {
        switch command {
        case .select: tool = .select
        case .draw: tool = .draw
        case .erase: tool = .erase
        case .quantize:
            let ids = selection.isEmpty ? Set(track?.notes.map(\.id) ?? []) : selection
            bulk { NoteSelection.quantize($0, ids: ids, grid: score.ppq / 4) }
        case .selectAll:
            selection = Set(track?.notes.map(\.id) ?? [])
            selectedNote = selection.first
        case .copy: copySelection()
        case .paste: pasteClipboard()
        case .duplicate, .playPause, .toStart: break
        }
    }

    /// Takes the chosen notes, so the same phrase can be laid down again later in the song.
    private func copySelection() {
        guard let track, !selection.isEmpty else { return }
        clipboard = NoteSelection.copying(track, ids: selection)
    }

    /// Puts them down so the first copied note lands on the playhead, and follows them there.
    private func pasteClipboard() {
        guard !clipboard.isEmpty else { return }
        mutateTrack { track in
            let result = NoteSelection.pasting(clipboard, into: track, at: player.position)
            track = result.track
            selection = result.ids
            selectedNote = result.ids.first
        }
    }

    /// One bulk edit through the same mutate path the single-note bar uses, so undo sees one step.
    private func bulk(_ body: @escaping (Track) -> Track) {
        mutateTrack { track in track = body(track) }
    }

    /// What the selected note is and what can be done to it without reaching for the mouse.
    private func noteBar(_ note: Note) -> some View {
        HStack(spacing: 6) {
            Text("\(note.name) · bar \(note.start / score.barTicks + 1) · \(note.length) ticks")
                .font(.caption)
                .monospacedDigit()
            Divider().frame(height: 14)
            Button {
                shift(note, semitones: -1)
            } label: {
                Image(systemName: "minus")
            }
            .help(Loc.t("One semitone down"))
            Button {
                shift(note, semitones: 1)
            } label: {
                Image(systemName: "plus")
            }
            .help(Loc.t("One semitone up"))
            Button {
                shift(note, semitones: -12)
            } label: {
                Text("−8ve")
            }
            .help(Loc.t("An octave down"))
            Button {
                shift(note, semitones: 12)
            } label: {
                Text("+8ve")
            }
            .help(Loc.t("An octave up"))
            Menu(Loc.t("Length")) {
                ForEach(
                    [score.ppq / 8, score.ppq / 4, score.ppq / 2, score.ppq, score.ppq * 2],
                    id: \.self
                ) { ticks in
                    Button("\(ticks) ticks") {
                        mutateNote(note.id) { $0.length = ticks }
                    }
                }
            }
            .frame(width: 92)
            velocityMenu(current: note.velocity) { level in
                mutateNote(note.id) { $0.velocity = level }
            }
            Button(Loc.t("Duplicate")) { duplicate(note) }
                .help(Loc.t("Put a copy right after it"))
            Button(role: .destructive) {
                deleteSelection()
            } label: {
                Image(systemName: "trash")
            }
            .help(Loc.t("Remove the note"))
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .padding(8)
    }

    /// How hard the notes are played. A menu rather than a slider, so a level is one click away and
    /// the chosen value reads in the label.
    private func velocityMenu(current: Int?, apply: @escaping (Int) -> Void) -> some View {
        Menu(current.map { "\(Loc.t("Velocity")) \($0)" } ?? Loc.t("Velocity")) {
            ForEach([40, 64, 96, 112, 127], id: \.self) { level in
                Button("\(level)") { apply(level) }
            }
        }
        .frame(width: 96)
        .help(Loc.t("How hard the chosen notes are played"))
    }

    private func shift(_ note: Note, semitones: Int) {
        mutateNote(note.id) { $0.pitch = min(127, max(0, $0.pitch + semitones)) }
    }

    private func duplicate(_ note: Note) {
        var copy = note
        copy = Note(
            pitch: note.pitch, start: note.start + note.length, length: note.length,
            velocity: note.velocity)
        mutateTrack { $0.notes.append(copy) }
        selectedNote = copy.id
    }

    /// Two octaves of keys: a press writes that pitch at the playhead and moves the playhead on,
    /// so a line is typed in one note at a time.
    private var keys: some View {
        HStack(spacing: 1) {
            Button {
                octave = max(0, octave - 1)
            } label: {
                Image(systemName: "chevron.left")
            }
            .help(Loc.t("An octave down"))
            ForEach(0..<24, id: \.self) { step in
                let pitch = (octave + 1) * 12 + step
                Button(Pitch.name(for: pitch)) { write(pitch) }
                    .buttonStyle(.borderless)
                    .frame(width: 30)
                    .background(
                        [1, 3, 6, 8, 10].contains(step % 12)
                            ? Color.primary.opacity(0.22) : Color.primary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 3))
            }
            Button {
                octave = min(8, octave + 1)
            } label: {
                Image(systemName: "chevron.right")
            }
            .help(Loc.t("An octave up"))
        }
        .controlSize(.small)
        .padding(4)
        .overlay(alignment: .topLeading) {
            Text(Loc.t("A W S E D F T G Y H U J K type notes at the playhead"))
                .font(.caption2)
                .foregroundStyle(A11y.secondary)
                .padding(2)
                .offset(y: -14)
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .padding(8)
    }

    /// Writes one note at the playhead on the open track, then leaves the playhead where the next
    /// note starts.
    private func write(_ pitch: Int) {
        guard trackID != nil else { return }
        let grid = score.ppq / 4
        let note = StepInput.note(
            pitch: pitch, at: player.position, length: grid, grid: grid)
        mutateTrack { $0.notes.append(note) }
        selectedNote = note.id
        player.seek(to: StepInput.nextCursor(after: note, grid: grid))
    }

    // MARK: Ruler and playhead

    /// What the grid says under the music: where the mouse is (bar, beat, note) or what is chosen,
    /// then the state of follow and zoom — so a hover answers "what note is this" without a click.
    private var statusRow: some View {
        HStack(spacing: 10) {
            if let tick = hoverTick, let pitch = hoverPitch {
                Text(
                    RollReadout.describe(
                        tick: tick, pitch: pitch, ppq: score.ppq,
                        beatsPerBar: score.beatsPerBar)
                )
                .monospacedDigit()
            } else if selection.count > 1 {
                Text("\(selection.count) " + Loc.t("notes chosen"))
                    .monospacedDigit()
            } else if let note = selectedNote.flatMap({ id in
                track?.notes.first { $0.id == id }
            }) {
                Text(
                    RollReadout.describe(
                        tick: note.start, pitch: note.pitch, ppq: score.ppq,
                        beatsPerBar: score.beatsPerBar)
                )
                .monospacedDigit()
            } else {
                Text(Loc.t("Point at the grid to read the bar, beat and note"))
            }
            Divider().frame(height: 12)
            Text(Loc.t(tool.help))
            Spacer(minLength: 0)
            Text("\(Int(zoom * 100))%")
                .monospacedDigit()
            Text(follow ? Loc.t("following") : Loc.t("still"))
        }
        .font(.caption)
        .foregroundStyle(A11y.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
    }

    /// Stretches the time axis so short notes become wide enough to carry their names.
    private var zoomControls: some View {
        HStack(spacing: 4) {
            Picker("", selection: $tool) {
                ForEach(NoteTool.allCases) { item in
                    Image(systemName: item.symbol).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 96)
            .help(tool.help)
            Button {
                showKeys.toggle()
            } label: {
                Image(systemName: "pianokeys")
            }
            .help(showKeys ? Loc.t("Hide the keys") : Loc.t("Type notes in from the keys"))
            Button {
                showKeysHelp.toggle()
            } label: {
                Image(systemName: "keyboard")
            }
            .help(Loc.t("Which key does what"))
            .popover(isPresented: $showKeysHelp, arrowEdge: .bottom) { keysHelp }
            Button {
                showNotesHelp = true
            } label: {
                Image(systemName: "questionmark.circle")
            }
            .accessibilityLabel(Loc.t("Notes help"))
            .help(Loc.t("How to draw a melody, in plain words"))
            Button {
                selection = Set(track?.notes.map(\.id) ?? [])
                selectedNote = selection.first
            } label: {
                Label("Select all", systemImage: "square.dashed")
                    .labelStyle(.titleAndIcon)
                    .font(.caption)
            }
            .disabled(track?.notes.isEmpty ?? true)
            .help(Loc.t("Choose every note in this lane, then move or quantize them together"))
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
            // Labelled, because an icon alone did not say what it switched.
            Button {
                follow.toggle()
            } label: {
                Label(
                    "Follow", systemImage: follow ? "arrow.right.to.line" : "arrow.left.and.right"
                )
                .labelStyle(.titleAndIcon)
                .font(.caption)
            }
            .help(
                follow
                    ? "The grid scrolls with the music — click to keep it still"
                    : "The grid stays where you scroll — click to follow the music")
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        .padding(6)
    }

    /// The words under the melody: one ribbon per sung line, placed where its notes are, tinted
    /// when the line has more syllables than notes to sing them on. It is the editor's guess at the
    /// split, not what the engine will sing, so it is marked with ≈.
    private func lyricsRow(width: CGFloat) -> some View {
        let lines = LyricsMap.lines(
            score: score, lyrics: lyrics, sections: sections, vocalTrackID: trackID)
        return Canvas { context, size in
            guard !lines.isEmpty else { return }
            context.draw(
                Text("≈").font(.system(size: 10)).foregroundStyle(A11y.secondary),
                at: CGPoint(x: gutter / 2, y: size.height / 2), anchor: .center)
            for line in lines {
                let start = gutter + CGFloat(Double(line.start) / ticksPerPixel)
                let length = CGFloat(Double(line.end - line.start) / ticksPerPixel)
                let box = CGRect(x: start, y: 2, width: max(40, length), height: size.height - 4)
                context.fill(
                    Path(roundedRect: box, cornerRadius: 3),
                    with: .color(
                        line.isShort ? A11y.warning.opacity(0.2) : Color.primary.opacity(0.06)))
                let words =
                    line.syllables.isEmpty
                    ? line.text : line.syllables.joined(separator: " ")
                context.draw(
                    Text(words).font(.system(size: 10))
                        .foregroundStyle(line.isShort ? A11y.warning : Color.primary),
                    at: CGPoint(x: box.minX + 5, y: box.midY), anchor: .leading)
            }
        }
        .frame(width: width, height: 22)
        .background(Color.primary.opacity(0.03))
        .help(
            lines.isEmpty
                ? Loc.t("Add lyrics and the words appear under the notes")
                : Loc.t("Which notes each line of the words is sung on"))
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
                        Text("\(beat / 4 + 1)").font(.system(size: 8)).foregroundStyle(
                            A11y.secondary),
                        at: CGPoint(x: x + 2, y: 8), anchor: .leading
                    )
                    // The harmony sits above its bar, so the grid reads like a lead sheet.
                    if let chord = score.chords[beat / 4] {
                        context.draw(
                            Text(chord).font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color.accentColor),
                            at: CGPoint(x: x + 3, y: 22), anchor: .leading
                        )
                    }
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
        // The line is placed with a real leading gap rather than an offset, because a scroll
        // target is found by layout: an offset line reports the same frame wherever it is drawn.
        // The id sits on the two-pixel line itself, so `scrollTo` centres the playhead instead of
        // the whole span from the first bar to it.
        return HStack(spacing: 0) {
            Color.clear.frame(width: max(0, x - 1), height: height)
            Rectangle()
                .fill(Color.accentColor)
                .frame(width: 2, height: height)
                .shadow(color: .accentColor.opacity(0.7), radius: 4)
                .id(anchor)
        }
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
                            .foregroundStyle(A11y.secondary),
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
                    .fill(
                        color(
                            for: note, selected: selection.contains(note.id),
                            sounding: sounding)
                    )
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
                    .onTapGesture {
                        if tool == .erase {
                            mutateTrack { $0.notes.removeAll { $0.id == note.id } }
                            selection.remove(note.id)
                            if selectedNote == note.id { selectedNote = nil }
                        } else if NSEvent.modifierFlags.contains(.shift) {
                            // Shift adds to the selection instead of replacing it.
                            if selection.contains(note.id) {
                                selection.remove(note.id)
                            } else {
                                selection.insert(note.id)
                            }
                            selectedNote = note.id
                        } else {
                            selection = [note.id]
                            selectedNote = note.id
                        }
                    }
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
                    if !selection.contains(noteID) { selection = [noteID] }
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

    /// One click adds a note while the draw tool is in hand; other tools leave the click alone.
    private func singleClick(range: ClosedRange<Int>, row: CGFloat) -> some Gesture {
        SpatialTapGesture()
            .onEnded { value in
                guard tool == .draw, let track, trackID != nil else { return }
                let point = value.location
                guard point.x > gutter,
                    noteID(at: point, in: track, range: range, row: row) == nil
                else { return }
                let tick = snap(Int((point.x - gutter) * ticksPerPixel))
                let index = Int(point.y / row)
                let pitch = min(range.upperBound, max(range.lowerBound, range.upperBound - index))
                let note = Note(pitch: pitch, start: tick, length: score.ppq / 4)
                mutateTrack { $0.notes.append(note) }
                selection = [note.id]
                selectedNote = note.id
            }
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
                selection = [note.id]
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
        guard !selection.isEmpty else { return }
        mutateTrack { $0.notes.removeAll { selection.contains($0.id) } }
        selection = []
        selectedNote = nil
    }
}

/// What a click on the note grid does.
enum NoteTool: String, CaseIterable, Identifiable {
    case select
    case draw
    case erase

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .select: "cursorarrow"
        case .draw: "pencil"
        case .erase: "eraser"
        }
    }

    var help: String {
        switch self {
        case .select: Loc.t("Drag notes to move them, double-click to add one")
        case .draw: Loc.t("Click to write a note")
        case .erase: Loc.t("Click a note to remove it")
        }
    }
}
