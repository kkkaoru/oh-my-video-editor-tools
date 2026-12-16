import AppKit
import MusicGenerateCore
import SwiftUI
import UniformTypeIdentifiers

/// One song: the prompt, the transport, the note editor, and the generation settings.
/// Every edit goes through `AppModel.update`, so the project JSON is saved as it changes.
struct EditorView: View {
    @Bindable var model: AppModel
    let project: Project

    @State private var showInspector = true
    @State private var showHelp = false
    @State private var choosingInput = false
    @State private var barsToFix = 0
    @State private var comparingTakes = false
    @State private var showLyrics = false
    /// Notes edits the score; Mix edits the arrangement the export is rendered from.
    @State private var mode: Mode = .notes
    /// How the notes are read: the piano roll to edit them, the sheet to check them.
    @State private var notesView: NotesView = .roll
    /// The mix reads as the timeline to arrange clips, or as strips to balance them.
    @State private var mixView: MixView = .arrangement
    /// Width of the track column, kept between launches like remiqora's resizable pane.
    @AppStorage("editorTrackListWidth") private var trackListWidth = 168.0

    private enum MixView: String, CaseIterable, Identifiable {
        case arrangement, mixer

        var id: String { rawValue }
        var label: String { Loc.t(self == .arrangement ? "Arrangement" : "Mixer") }
        var symbol: String { self == .arrangement ? "rectangle.split.3x1" : "slider.vertical.3" }
    }

    private enum NotesView: String, CaseIterable, Identifiable {
        case roll, sheet, words, abc

        var id: String { rawValue }
        var label: String {
            switch self {
            case .roll: Loc.t("Piano roll")
            case .sheet: Loc.t("Sheet")
            case .words: Loc.t("By words")
            case .abc: "ABC"
            }
        }
        var symbol: String {
            switch self {
            case .roll: "pianokeys"
            case .sheet: "music.note.list"
            case .words: "text.line.first.and.arrowtriangle.forward"
            case .abc: "text.alignleft"
            }
        }
    }

    private enum Mode: String, CaseIterable, Identifiable {
        case notes, mix

        var id: String { rawValue }
        var label: String { Loc.t(self == .notes ? "Notes" : "Mix") }
        var symbol: String { self == .notes ? "pianokeys" : "slider.vertical.3" }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            modeBar
            Divider()
            if mode == .notes {
                transport
                Divider()
                if notesView == .roll {
                    HStack(spacing: 0) {
                        trackList
                        trackListHandle
                        PianoRollView(
                            score: binding(\.score),
                            trackID: model.selectedTrack,
                            selectedNote: $model.selectedNote,
                            player: model.player,
                            lyrics: project.lyrics,
                            sections: project.sections
                        )
                    }
                } else if notesView == .sheet {
                    SheetView(
                        score: project.score, trackID: model.selectedTrack,
                        lyrics: project.lyrics, sections: project.sections)
                } else if notesView == .words {
                    WordsView(
                        score: project.score, lyrics: project.lyrics, sections: project.sections,
                        trackID: model.selectedTrack
                    ) { start in
                        model.player.seek(to: start)
                    }
                } else {
                    AbcPane(score: project.score, title: project.title) { parsed in
                        model.replaceScore(parsed, reason: "ABC text")
                    }
                }
                SongOverviewStrip(
                    score: project.score, sections: project.sections, player: model.player
                ) { bar in
                    model.player.seek(to: max(0, bar - 1) * 4 * project.score.ppq)
                }
                Divider()
                logView
            } else {
                if mixView == .mixer {
                    MixerView(model: model, project: project)
                } else {
                    TimelineView(model: model, project: project)
                }
                Divider()
                logView
            }
        }
        .toolbar { toolbar }
        .inspector(isPresented: $showInspector) {
            GenerationInspector(
                model: model, project: project, comparingTakes: $comparingTakes
            )
            .inspectorColumnWidth(min: 260, ideal: 300, max: 380)
        }
        .navigationTitle(project.title)
        .fileImporter(
            isPresented: $choosingInput, allowedContentTypes: [.audio, .image, .midi],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                model.importInput(url)
            }
        }
        .sheet(isPresented: $showHelp) { HelpView() }
        .sheet(isPresented: $showLyrics) { lyricsSheet }
        .sheet(isPresented: $comparingTakes) { TakeCompareView(model: model) }
        .sheet(isPresented: $model.showModels) { ModelsView(model: model) }
        .sheet(item: $model.pendingMIDI) { pending in
            MidiTrackChoice(pending: pending) { chosen, octaves, tempo in
                model.applyMIDIImport(chosen, octaves: octaves, tempo: tempo)
            }
        }
        .onAppear { barsToFix = project.score.barCount }
    }

    /// The words over the whole window, with the form at hand so a section header is one press.
    private var lyricsSheet: some View {
        let words = binding(\.lyrics)
        return VStack(alignment: .leading, spacing: 12) {
            Text(Loc.t("Lyrics")).font(.title2.bold())
            TextEditor(text: words)
                .font(.body.monospaced())
                .frame(minWidth: 620, minHeight: 420)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(A11y.secondary.opacity(0.3)))
            HStack(spacing: 8) {
                Text(Loc.t("Insert a section")).font(.caption).foregroundStyle(A11y.secondary)
                ForEach(project.sections) { section in
                    Button("[\(section.name)]") {
                        words.wrappedValue +=
                            (words.wrappedValue.isEmpty ? "" : "\n") + "[\(section.name)]\n"
                    }
                }
                Spacer()
                Button(Loc.t("Close")) { showLyrics = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }

    /// A binding into the open project, written back through the model so it is saved.
    private func binding<T>(_ keyPath: WritableKeyPath<Project, T>) -> Binding<T> {
        Binding(
            get: { model.project?[keyPath: keyPath] ?? project[keyPath: keyPath] },
            set: { value in model.update { $0[keyPath: keyPath] = value } }
        )
    }

    // MARK: Sections

    /// Other songs that already have notes, newest first, for borrowing a melody.
    private var otherSongs: [Project] {
        model.projects
            .filter { $0.id != project.id && !$0.score.tracks.isEmpty && !$0.library.isTrashed }
            .sorted { $0.modifiedAt > $1.modifiedAt }
    }

    private var modeBar: some View {
        HStack(spacing: 8) {
            Picker("", selection: $mode) {
                ForEach(Mode.allCases) { mode in
                    Label(mode.label, systemImage: mode.symbol).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 190)
            if mode == .notes {
                Picker("", selection: $notesView) {
                    ForEach(NotesView.allCases) { view in
                        Label(view.label, systemImage: view.symbol).tag(view)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 200)
            }
            if mode == .notes, !otherSongs.isEmpty {
                Menu {
                    ForEach(otherSongs) { song in
                        Button(song.title) { model.adoptNotes(of: song) }
                    }
                } label: {
                    Label(Loc.t("Notes from a song"), systemImage: "square.on.square.dashed")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Use another song's notes here, at this song's tempo and meter")
            }
            Spacer()
            if mode == .mix {
                Picker("", selection: $mixView) {
                    ForEach(MixView.allCases) { view in
                        Label(view.label, systemImage: view.symbol).tag(view)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 200)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.02))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                TextField("Title", text: binding(\.title))
                    .textFieldStyle(.plain)
                    .font(.title2.weight(.semibold))
                Spacer()
                if let audio = model.store.audioURL(for: project),
                    FileManager.default.fileExists(atPath: audio.path)
                {
                    Button {
                        NSWorkspace.shared.open(audio)
                    } label: {
                        Label(Loc.t("Open audio"), systemImage: "waveform")
                    }
                    .help("Open the rendered song in a player")
                }
                generateButton
            }
            // What went wrong last time, still here after a relaunch, with the engine's own words
            // folded away underneath.
            if let failure = model.takeError, !model.activity.isBusy {
                failureLine(failure)
            }
            TextField(
                "Describe the song: genre, instruments, mood, tempo", text: binding(\.prompt),
                axis: .vertical
            )
            .textFieldStyle(.roundedBorder)
            .lineLimit(1...3)
            // The engines read style tags in English, so a tag in another script gets one quiet
            // line. It never blocks the run: the words are still sent as they are.
            if StyleTags.hasNonLatinTag(project.prompt) {
                Text(
                    Loc.t(
                        "Style tags are read in English: a tag in another script may not reach the engine as meant."
                    )
                )
                .font(.caption)
                .foregroundStyle(A11y.warning)
            }
            HStack(alignment: .top) {
                TextField(
                    "Lyrics (optional, blank for instrumental)", text: binding(\.lyrics),
                    axis: .vertical
                )
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...4)
                Button {
                    model.writeLyrics(from: "")
                } label: {
                    Label(Loc.t("Write the lyrics"), systemImage: "text.quote")
                }
                .disabled(model.activity.isBusy)
                .help(Loc.t("One block per section, written by the prompt model"))
                Button {
                    showLyrics = true
                } label: {
                    Label(
                        Loc.t("Expand the lyrics"),
                        systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .help(Loc.t("The words take the whole window, so a whole song fits"))
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(Loc.t("Tempo")).font(.caption).foregroundStyle(A11y.secondary)
                        TextField(
                            "BPM", value: binding(\.score.tempoBPM),
                            format: .number.precision(.fractionLength(0...2))
                        )
                        .frame(width: 70)
                        .textFieldStyle(.roundedBorder)
                    }
                    HStack {
                        Text(Loc.t("Seed")).font(.caption).foregroundStyle(A11y.secondary)
                        TextField("random", value: binding(\.seed), format: .number)
                            .frame(width: 70)
                            .textFieldStyle(.roundedBorder)
                    }
                    HStack {
                        Text(Loc.t("Key")).font(.caption).foregroundStyle(A11y.secondary)
                        Picker("", selection: keyTonic) {
                            Text(Loc.t("Any key")).tag(-1)
                            ForEach(0..<12, id: \.self) { index in
                                Text(KeyScale.tonics[index]).tag(index)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 70)
                        Picker("", selection: keyMode) {
                            ForEach(KeyScale.modes, id: \.id) { mode in
                                Text(mode.name).tag(mode.id)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 130)
                    }
                    HStack {
                        Text(Loc.t("Meter")).font(.caption).foregroundStyle(A11y.secondary)
                        Picker("", selection: binding(\.score.meter)) {
                            ForEach(Score.meters, id: \.self) { meter in
                                Text(meter).tag(meter)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 80)
                    }
                }
            }
        }
        .padding(12)
    }

    /// The key to write in: a tonic and a scale, saved as "<tonic> <scale>" in the song.
    private var keyTonic: Binding<Int> {
        Binding(
            get: { KeyScale.parse(project.settings.keyScale)?.tonic ?? -1 },
            set: { tonic in
                guard tonic >= 0 else {
                    binding(\.settings.keyScale).wrappedValue = nil
                    return
                }
                let mode = KeyScale.parse(project.settings.keyScale)?.mode ?? KeyScale.modes[0]
                binding(\.settings.keyScale).wrappedValue =
                    KeyScale(tonic: tonic, mode: mode).text
            })
    }

    private var keyMode: Binding<String> {
        Binding(
            get: { KeyScale.parse(project.settings.keyScale)?.mode.id ?? KeyScale.modes[0].id },
            set: { id in
                guard let mode = KeyScale.modes.first(where: { $0.id == id }) else { return }
                let tonic = KeyScale.parse(project.settings.keyScale)?.tonic ?? 0
                binding(\.settings.keyScale).wrappedValue = KeyScale(tonic: tonic, mode: mode).text
            })
    }

    /// Play, rewind, the clock, free seeking, and what the selected note is.
    private var transport: some View {
        HStack(spacing: 12) {
            Button {
                model.togglePlayback()
            } label: {
                Image(systemName: model.player.isPlaying ? "pause.fill" : "play.fill")
            }
            .buttonStyle(.borderless)
            .help(Loc.t("Play or pause the score"))
            .accessibilityLabel(Loc.t("Play or pause the score"))
            .keyboardShortcut(.space, modifiers: [])

            Button {
                model.player.rewind()
            } label: {
                Image(systemName: "backward.end.fill")
            }
            .buttonStyle(.borderless)
            .help(Loc.t("Back to the start"))
            .accessibilityLabel(Loc.t("Back to the start"))

            Button {
                model.player.stop()
            } label: {
                Image(systemName: "stop.fill")
            }
            .buttonStyle(.borderless)
            .help(Loc.t("Stop the score and go back to the start"))
            .accessibilityLabel(Loc.t("Stop the score and go back to the start"))

            Text(model.player.timeText)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .frame(width: 62, alignment: .trailing)
                .help("Playhead time")

            Slider(
                value: Binding(
                    get: { Double(model.player.position) },
                    set: { model.player.seek(to: Int($0)) }
                ),
                in: 0...Double(max(1, project.score.extent))
            )
            .controlSize(.small)
            .help("Drag to seek anywhere")

            Text(String(format: "%.1f s", Double(project.score.extent) * model.secondsPerTick))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(A11y.secondary)
                .frame(width: 54, alignment: .leading)

            Toggle(isOn: Binding(get: { model.player.loop }, set: { model.player.loop = $0 })) {
                Image(systemName: "repeat")
            }
            .toggleStyle(.button)
            .buttonStyle(.borderless)
            .help("Repeat the score while the playhead runs")

            Divider().frame(height: 16)

            if let note = selectedNote {
                Text(note.description(ppq: project.score.ppq, tempo: project.score.tempoBPM))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(A11y.secondary)
            } else {
                Text(Loc.t("←/→ a beat · shift a bar · click the ruler to seek"))
                    .font(.system(size: 10))
                    .foregroundStyle(A11y.secondary)
            }
            Spacer()
            Text("\(project.score.tracks.count) tracks · \(project.score.noteCount) notes")
                .font(.system(size: 10))
                .foregroundStyle(A11y.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.03))
    }

    /// The one action the whole app is for, so it is a labelled button inside the song
    /// instead of a glyph a narrow toolbar can hide.
    @ViewBuilder
    private var generateButton: some View {
        switch model.activity {
        case .generating, .transcribing, .arranging, .separating, .writing:
            HStack(spacing: 8) {
                VStack(alignment: .trailing, spacing: 2) {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(model.activity.label ?? "Working…")
                            .font(.callout)
                    }
                    // What the step is doing, how far it has got and how long it has run: the
                    // engine's own percentage when it prints one, a clock in between.
                    Text(
                        "\(model.stepDetail ?? "starting…") · \(model.stepSeconds) s"
                    )
                    .font(.caption2)
                    .foregroundStyle(A11y.secondary)
                    .lineLimit(1)
                    if let fraction = model.stepFraction {
                        ProgressView(value: fraction)
                            .frame(width: 180)
                    }
                    if model.liveListening {
                        Text(Loc.t("Listening as it is made"))
                            .font(.caption2)
                            .foregroundStyle(A11y.secondary)
                    }
                }
                Button("Cancel", role: .destructive) { model.cancel() }
            }
        case .idle, .failed:
            Button {
                model.generate()
            } label: {
                Label(Loc.t("Generate song"), systemImage: "sparkles")
                    .font(.callout.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.generateBlocker != nil)
            .help(
                model.generateBlocker
                    ?? "\(project.settings.backend.label) writes the audio locally"
            )
            .keyboardShortcut("r")
            Button {
                model.enqueueGeneration()
            } label: {
                Label(Loc.t("Queue"), systemImage: "text.badge.plus")
            }
            .help("Start this song when the engine is free instead of now")
            .disabled(model.generateBlocker != nil)
            Button {
                model.liveListen.toggle()
            } label: {
                Label(
                    Loc.t("Listen while it is made"),
                    systemImage: model.liveListen ? "ear.fill" : "ear"
                )
                .font(.caption)
            }
            .help(Loc.t("Play the take as the engine writes it"))
        }
        if !model.queue.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "list.bullet.rectangle").font(.caption)
                Text("\(model.queue.jobs.count) queued")
                    .font(.caption)
                Button(Loc.t("Clear")) {
                    model.queue.jobs.removeAll()
                    model.queue.save()
                }
                .font(.caption)
                .buttonStyle(.borderless)
            }
            .foregroundStyle(A11y.secondary)
        }
    }

    private func failureLine(_ failure: TakeError) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(A11y.warning)
                Text(Loc.t(failure.title)).font(.callout.weight(.semibold))
                Button(Loc.t("Forget this error")) { model.forgetFailure() }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help(Loc.t("Hide this line until the next failure"))
            }
            Text(Loc.t(failure.advice)).font(.caption).foregroundStyle(A11y.secondary)
            if failure.known {
                DisclosureGroup(Loc.t("What the engine said")) {
                    Text(failure.raw)
                        .font(.caption2)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.caption)
            } else {
                Text(failure.raw).font(.caption2).textSelection(.enabled)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(A11y.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private var selectedNote: Note? {
        guard let id = model.selectedNote else { return nil }
        return project.score.tracks.flatMap(\.notes).first { $0.id == id }
    }

    /// The track column keeps the width the listener dragged it to, so a long track name is not
    /// read one truncated line at a time.
    private var trackListHandle: some View {
        Rectangle()
            .fill(Color.secondary.opacity(0.25))
            .frame(width: 1)
            .overlay {
                Rectangle()
                    .fill(.clear)
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                trackListWidth = min(
                                    420, max(120, trackListWidth + value.translation.width))
                            }
                    )
                    .onTapGesture(count: 2) { trackListWidth = 168 }
            }
            .accessibilityLabel(Loc.t("Track column width"))
    }

    private var trackList: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(Loc.t("Tracks")).font(.caption.weight(.semibold)).foregroundStyle(A11y.secondary)
                .padding(8)
            List(selection: $model.selectedTrack) {
                ForEach(project.score.tracks) { track in
                    HStack {
                        Text(track.name).lineLimit(1)
                        Spacer()
                        Text("\(track.notes.count)").font(.caption2).foregroundStyle(A11y.secondary)
                    }
                    .tag(track.id)
                }
            }
            .listStyle(.sidebar)
            .frame(width: trackListWidth)
        }
    }

    private var logView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(model.log.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(A11y.secondary)
                            .id(index)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            }
            .frame(height: 88)
            .onChange(of: model.log.count) { _, count in
                proxy.scrollTo(count - 1, anchor: .bottom)
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            switch model.activity {
            case .idle, .failed:
                Button {
                    model.generate()
                } label: {
                    Label(Loc.t("Generate"), systemImage: "sparkles")
                }
                .disabled(
                    !model.runtimeReady
                        || (project.prompt.isEmpty && project.title.isEmpty
                            && project.settings.source == .text)
                )
                .help("ACE Music V1 Flash writes the song locally with MLX")
                Button {
                    model.transcribe()
                } label: {
                    Label(Loc.t("Transcribe"), systemImage: "pianokeys")
                }
                .disabled(project.audioFile == nil || model.muscriptorReady != true)
                .help(
                    model.muscriptorReady == true
                        ? "MuScriptor turns the audio into editable MIDI"
                        : "Press Check in the engine section first: MuScriptor's weights are gated on Hugging Face"
                )
            case .generating, .transcribing, .arranging, .separating, .writing:
                ProgressView().controlSize(.small)
                Button("Cancel", role: .destructive) { model.cancel() }
            }
            Button {
                chooseInput()
            } label: {
                Label(Loc.t("Add input"), systemImage: "square.and.arrow.down")
            }
            .help("Use a picture, a recording or a MIDI file as the source")
            Button {
                model.undo()
            } label: {
                Label(Loc.t("Undo"), systemImage: "arrow.uturn.backward")
            }
            .disabled(!model.canUndo)
            .keyboardShortcut("z", modifiers: .command)
            Button {
                model.redo()
            } label: {
                Label(Loc.t("Redo"), systemImage: "arrow.uturn.forward")
            }
            .disabled(!model.canRedo)
            .keyboardShortcut("z", modifiers: [.command, .shift])
            Button {
                exportMIDI()
            } label: {
                Label(Loc.t("Export MIDI"), systemImage: "square.and.arrow.up")
            }
            .disabled(project.score.tracks.isEmpty)
            .help("Write a Standard MIDI File that Logic Pro opens")
            Button {
                showHelp = true
            } label: {
                Label(Loc.t("Help"), systemImage: "questionmark.circle")
            }
            .keyboardShortcut("?", modifiers: [])
            .help("What each part of the screen does, and the keys")
            Toggle(isOn: $showInspector) {
                Label("Settings", systemImage: "slider.horizontal.3")
            }
            .toggleStyle(.button)
            Button {
                model.showModels = true
            } label: {
                Label(Loc.t("Engines and settings"), systemImage: "gearshape")
            }
            .help(Loc.t("Which engines can run here, and where their weights live"))
        }
    }

    private func chooseInput() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .image, .midi]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a picture, a recording or a MIDI file"
        if panel.runModal() == .OK, let url = panel.url { model.importInput(url) }
    }

    private func exportMIDI() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.midi]
        panel.nameFieldStringValue = "\(project.title).mid"
        panel.message = "Save a Standard MIDI File for Logic Pro"
        if panel.runModal() == .OK, let url = panel.url { model.exportMIDI(to: url) }
    }
}

/// The generation controls: what the song is made from, how long it is, whether it loops and
/// whether it is built in pieces.
struct GenerationInspector: View {
    @Bindable var model: AppModel
    let project: Project
    @Binding var comparingTakes: Bool

    @State private var bars = 16
    @State private var presetName = ""
    /// The idea typed on the home page of the inspector, before a prompt is written from it.
    @State private var idea = ""
    @State private var detailed = false
    @State private var showMIDIPanel = false
    @State private var showCoverStudio = false

    var body: some View {
        Form {
            Section(Loc.t("What shall we make?")) {
                TextField(
                    Loc.t("Describe the song in a sentence or two"), text: $idea, axis: .vertical
                )
                .lineLimit(2...4)
                HStack {
                    Button {
                        model.writePrompt(from: idea)
                    } label: {
                        Label(Loc.t("Write the prompt"), systemImage: "text.bubble")
                    }
                    .disabled(
                        model.activity.isBusy || idea.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button {
                        model.composeFromIdea(idea)
                    } label: {
                        Label(Loc.t("Compose the whole song"), systemImage: "wand.and.stars")
                    }
                    .disabled(
                        model.activity.isBusy || idea.trimmingCharacters(in: .whitespaces).isEmpty
                    )
                    .help(
                        Loc.t(
                            "One phrase, and the model writes the name, the caption, the form and the words in one go."
                        ))
                    Spacer()
                    Picker("", selection: $detailed) {
                        Text(Loc.t("Simple")).tag(false)
                        Text(Loc.t("Detailed")).tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 150)
                }
                Text(
                    detailed
                        ? "Every field is shown."
                        : Loc.t("Only what a song needs; nothing typed is lost when you switch.")
                )
                .font(.caption)
                .foregroundStyle(A11y.secondary)
            }

            Section(Loc.t("Engine")) {
                HStack(spacing: 6) {
                    Image(systemName: "memorychip").font(.caption)
                    Text(
                        model.status.unifiedMemory
                            ? "Unified memory \(model.status.availableText) free of \(model.status.totalText)"
                            : "Memory \(model.status.availableText) free of \(model.status.totalText)"
                    )
                    .font(.caption)
                    .foregroundStyle(A11y.secondary)
                }
                Button {
                    model.refreshStatus()
                } label: {
                    Label(Loc.t("Check the memory"), systemImage: "arrow.clockwise")
                }
                Button(role: .destructive) {
                    model.unloadEngine()
                } label: {
                    Label(Loc.t("Unload the engine"), systemImage: "eject")
                }
                .disabled(model.activity == .idle)
                .help("Stop the running generation and free the model's memory")
                // The interpreter and weights live on a removable volume, and macOS does not
                // always keep the permission it asks for. Nothing here is read until Check is
                // pressed, so launching the app does not raise the prompt; a folder picked in the
                // panel is one the app may read, which is the reliable way in.
                VStack(alignment: .leading, spacing: 4) {
                    Text(Loc.t("Engine folder"))
                        .font(.caption)
                        .foregroundStyle(A11y.secondary)
                    Text(model.paths.location)
                        .font(.caption2)
                        .foregroundStyle(A11y.secondary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                    HStack(spacing: 6) {
                        Button {
                            model.probeEngines()
                        } label: {
                            Label(
                                model.hasProbed ? Loc.t("Check again") : Loc.t("Check"),
                                systemImage: "arrow.clockwise")
                        }
                        .controlSize(.small)
                        .disabled(model.activity.isBusy)
                        Button(Loc.t("Choose…")) { model.chooseRuntimeFolder() }
                            .controlSize(.small)
                            .disabled(model.activity.isBusy)
                    }
                    Text(
                        model.hasProbed
                            ? (model.runtimeReady
                                ? Loc.t("Ready") : Loc.t("Needs the missing pieces listed below"))
                            : Loc.t("Not checked yet — press Check when the volume is mounted")
                    )
                    .font(.caption)
                    .foregroundStyle(
                        model.hasProbed && !model.runtimeReady ? A11y.warning : A11y.secondary)
                }
                Picker(Loc.t("Model"), selection: backendBinding) {
                    ForEach(model.backendStatuses) { status in
                        Text(
                            status.isAvailable
                                ? status.backend.label : "\(status.backend.label) (not installed)"
                        )
                        .tag(status.backend)
                    }
                }
                Text(
                    model.backendStatuses.first { $0.backend == project.settings.backend }?.summary
                        ?? ""
                )
                .font(.caption)
                .foregroundStyle(A11y.secondary)
                if project.settings.backend == .yue2 {
                    Picker(Loc.t("Score plan"), selection: yueCotBinding) {
                        ForEach(YueCotMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    Text(yueCotBinding.wrappedValue.detail)
                        .font(.caption)
                        .foregroundStyle(A11y.secondary)
                }
                if project.settings.backend == .magentaRealTime3 {
                    Picker(Loc.t("Part to add"), selection: magentaRoleBinding) {
                        Text(Loc.t("Follow the recording")).tag(MagentaRole?.none)
                        ForEach(MagentaRole.allCases) { role in
                            Text(role.label).tag(MagentaRole?.some(role))
                        }
                    }
                    Text(
                        Loc.t(
                            "Audio to audio: keeps the recording's timing and adds the chosen part, or follows it when no part is chosen."
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(A11y.secondary)
                }
            }

            Section(Loc.t("Source")) {
                Picker(Loc.t("Make it from"), selection: sourceBinding) {
                    ForEach(GenerationSource.allCases) { source in
                        Text(source.label).tag(source)
                    }
                }
                .pickerStyle(.inline)
                Text(project.settings.source.detail)
                    .font(.caption)
                    .foregroundStyle(A11y.secondary)
                if !project.score.tracks.isEmpty {
                    Toggle(Loc.t("Sing these notes"), isOn: singNotesBinding)
                    Text(
                        Loc.t(
                            "ACE sings the score's notes instead of writing its own melody. Without words the vocal part is left out and the score is played."
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(A11y.secondary)
                }
                if let name = inputName {
                    LabeledContent("File") {
                        Text(name).lineLimit(1).truncationMode(.middle)
                    }
                }
            }

            Section(Loc.t("Quality")) {
                Picker(Loc.t("Quality"), selection: qualityBinding) {
                    ForEach(Quality.allCases) { step in
                        Text(step.label).tag(step)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text(qualityBinding.wrappedValue.detail)
                    .font(.caption)
                    .foregroundStyle(A11y.secondary)
                Stepper(value: stepsBinding, in: 1...100) {
                    Text("\(Loc.t("Engine steps")): \(stepsBinding.wrappedValue)")
                        .monospacedDigit()
                }
                Stepper(value: cfgBinding, in: 1...20, step: 0.5) {
                    Text(
                        "\(Loc.t("Guidance")): "
                            + cfgBinding.wrappedValue.formatted(
                                .number.precision(.fractionLength(1)))
                    )
                    .monospacedDigit()
                }
                if model.project?.settings.steps != nil
                    || model.project?.settings.cfgScale != nil
                {
                    Button(Loc.t("Back to the engine's own values")) {
                        model.updateSettings {
                            $0.steps = nil
                            $0.cfgScale = nil
                        }
                    }
                    .font(.caption)
                }
                Text(
                    Loc.t(
                        "Both are the engine's own dials: more steps is slower and more detailed, guidance above 1 follows the prompt harder."
                    )
                )
                .font(.caption)
                .foregroundStyle(A11y.secondary)
            }

            Section(Loc.t("Takes to make")) {
                Picker(Loc.t("Takes"), selection: takesBinding) {
                    Text("1").tag(1)
                    Text("2").tag(2)
                    Text("4").tag(4)
                }
                .pickerStyle(.segmented)
                Text(
                    Loc.t("Each take is kept, so the best one can be starred and the rest dropped.")
                )
                .font(.caption)
                .foregroundStyle(A11y.secondary)
            }

            if detailed {
                Section(Loc.t("Presets")) {
                    ForEach(model.presets.presets) { preset in
                        HStack {
                            Button {
                                model.applyPreset(preset)
                            } label: {
                                Text(preset.name).font(.caption)
                            }
                            .buttonStyle(.borderless)
                            Spacer()
                            Button {
                                model.deletePreset(preset.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    HStack {
                        TextField("Preset name", text: $presetName)
                        Button(Loc.t("Save")) {
                            model.savePreset(presetName)
                            presetName = ""
                        }
                        .disabled(presetName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }

            }
            Section(Loc.t("Length")) {
                HStack {
                    Text(Loc.t("Seconds"))
                    TextField(
                        "auto", value: secondsBinding,
                        format: .number.precision(.fractionLength(0...1))
                    )
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
                }
                HStack {
                    Text(Loc.t("Bars"))
                    TextField("auto", value: barsBinding, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 80)
                }
                HStack {
                    Text(Loc.t("Fix length"))
                    TextField("bars", value: $bars, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 60)
                    Button(Loc.t("Apply")) {
                        model.fixDuration(bars: bars)
                    }
                    .help("Trim the score to this many bars and use it for the next generation")
                }
                Text(
                    Loc.t(
                        "Every take is cut to this length. A loop fills it by repeating, anything else is padded with silence."
                    )
                )
                .font(.caption)
                .foregroundStyle(A11y.secondary)
            }

            Section(Loc.t("After the song")) {
                Toggle(
                    Loc.t("Write the notes (MIDI) when the audio is done"), isOn: transcribeBinding)
                Text(
                    Loc.t(
                        "The finished audio goes to muscriptor, and the notes open in the piano roll."
                    )
                )
                .font(.caption)
                .foregroundStyle(A11y.secondary)
            }

            Section(Loc.t("Shape")) {
                Toggle(Loc.t("Seamless loop"), isOn: loopBinding)
                    .help("Fold the tail into the head so the song repeats without a seam")
                Stepper(value: segmentsBinding, in: 1...8) {
                    Text("Segments: \(project.settings.segments)")
                }
                .help("Generate in pieces and stitch them, for a long song")
                HStack {
                    Text(Loc.t("Crossfade"))
                    TextField(
                        "s", value: crossfadeBinding, format: .number.precision(.fractionLength(2))
                    )
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 60)
                    Text("s").foregroundStyle(A11y.secondary)
                }
            }

            if project.settings.source == .audio {
                Section(Loc.t("Against the recording")) {
                    Picker(Loc.t("Place"), selection: placementBinding) {
                        ForEach(Placement.allCases) { placement in
                            Text(placement.label).tag(placement)
                        }
                    }
                    Toggle(Loc.t("Repeat to cover it"), isOn: repeatBinding)
                        .help("Loop the new part until it is as long as the recording")
                }
            }

            Section(Loc.t("Stems")) {
                stemsSection
            }

            Section("Notes") {
                notesDriftLine
                if project.score.noteCount > 0 {
                    Text(project.notesFrom?.cardTitle ?? Loc.t("Your notes"))
                        .font(.caption)
                        .foregroundStyle(A11y.secondary)
                }
                Button(Loc.t("Import MIDI…")) { importMIDI() }
                Button(Loc.t("Import ABC…")) { importABC() }
                Button(Loc.t("Paste ABC")) {
                    model.pasteABC(NSPasteboard.general.string(forType: .string) ?? "")
                }
                .help(Loc.t("An ABC tune on the clipboard becomes this song's notes"))
                Button(Loc.t("MIDI per part")) { showMIDIPanel = true }
                    .help(Loc.t("Each part of the score can be heard and written on its own."))
                Toggle(
                    model.midiInputReady ? "Keyboard input is on" : "Play notes in from a keyboard",
                    isOn: Binding(
                        get: { model.midiInputReady },
                        set: { _ in model.toggleMidiInput() }))
                Menu {
                    ForEach(ScoreExport.Format.allCases) { format in
                        Button(format.label) { exportScore(as: format) }
                    }
                } label: {
                    Label("Export the notes", systemImage: "square.and.arrow.up")
                }
                .disabled(project.score.tracks.isEmpty)
                Text("MIDI for Logic Pro, ABC for ACE Music, MusicXML for notation apps.")
                    .font(.caption)
                    .foregroundStyle(A11y.secondary)
                checksList(project)
            }
            .task(id: "\(project.lyrics)|\(project.prompt)") {
                // The words and the style were left alone: judge the change, never mid-typing.
                guard model.notesChange == .aside else { return }
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                model.setNotesAside()
            }

            if detailed {
                Section("AI arranger") {
                    Picker("Task", selection: $model.arrangerTask) {
                        ForEach(Arranger.Task.allCases) { task in
                            Text(task.label).tag(task)
                        }
                    }
                    if model.arrangerTask == .addPart {
                        Picker("Part", selection: $model.arrangerPart) {
                            ForEach(Arranger.Part.allCases) { part in
                                Text(part.label).tag(part)
                            }
                        }
                    }
                    Text(model.arrangerTask.detail)
                        .font(.caption)
                        .foregroundStyle(A11y.secondary)
                    Stepper(
                        value: $model.arrangerSeconds, in: 4...120, step: 4
                    ) {
                        Text("Length: \(Int(model.arrangerSeconds)) s")
                    }
                    Stepper(value: $model.arrangerVariants, in: 1...4) {
                        Text("\(Loc.t("Variants:")) \(model.arrangerVariants)")
                    }
                    Button {
                        model.arrange(prompt: "")
                    } label: {
                        Label("Write it onto a new lane", systemImage: "wand.and.stars")
                    }
                    .disabled(model.activity.isBusy)
                }

            }

            // Always available: a sound is its own job, not a detail of the song form.
            Section(Loc.t("Samples")) {
                Picker(Loc.t("Kind"), selection: $model.sampleKind) {
                    ForEach(SampleMaker.Kind.allCases) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
                Text(model.sampleKind.detail)
                    .font(.caption)
                    .foregroundStyle(A11y.secondary)
                if model.sampleKind == .loop {
                    Stepper(value: $model.sampleBars, in: 1...8) {
                        Text("\(Loc.t("Bars:")) \(model.sampleBars)")
                    }
                } else {
                    Stepper(value: $model.sampleSeconds, in: 0.5...30, step: 0.5) {
                        Text("\(Loc.t("Length:")) \(model.sampleSeconds, specifier: "%.1f") s")
                    }
                }
                TextField(Loc.t("Describe the sound"), text: $model.sampleDescription)
                Stepper(value: $model.sampleVariants, in: 1...4) {
                    Text("\(Loc.t("Variants:")) \(model.sampleVariants)")
                }
                .help("Make several in a row, each on its own lane, so the best one is kept")
                Button {
                    model.makeSample(kind: model.sampleKind, description: model.sampleDescription)
                } label: {
                    Label(Loc.t("Make a sound onto a new lane"), systemImage: "waveform.badge.plus")
                }
                .disabled(model.activity.isBusy)
            }

            Section(Loc.t("LoRA training data")) {
                TextField(Loc.t("Set name"), text: $model.loraName)
                TextField(Loc.t("Trigger word"), text: $model.loraTrigger)
                HStack {
                    Button(Loc.t("Add recordings…")) {
                        let panel = NSOpenPanel()
                        panel.allowsMultipleSelection = true
                        panel.canChooseDirectories = false
                        panel.message = Loc.t("Recordings to learn this sound from")
                        if panel.runModal() == .OK { model.addLoraAudio(panel.urls) }
                    }
                    Button(Loc.t("Save the set")) { model.saveLoraDataset() }
                }
                .controlSize(.small)
                ForEach(model.loraDatasets) { dataset in
                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(dataset.name)
                            Text(
                                "\(dataset.files.count) recordings\(dataset.trigger.isEmpty ? "" : " · \(dataset.trigger)")"
                            )
                            .font(.caption2)
                            .foregroundStyle(A11y.secondary)
                        }
                        Spacer()
                        Button {
                            model.deleteLoraDataset(dataset)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                }
                Button {
                    model.trainLora()
                } label: {
                    Label(Loc.t("Train the set"), systemImage: "graduationcap")
                }
                .disabled(model.loraBlocker != nil)
                Text(model.loraBlocker ?? Loc.t("ACE-Step will train on this set."))
                    .font(.caption)
                    .foregroundStyle(A11y.secondary)
            }

            Section(Loc.t("Form")) {
                Button {
                    model.suggestSections()
                } label: {
                    Label("Mark the form", systemImage: "rectangle.split.3x1")
                }
                .disabled(project.score.noteCount == 0)
                // The form is editable: a guessed section is dragged onto the right bars, and a
                // hand-drawn one is added where the song needs it.
                ForEach(project.sections) { section in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            TextField(
                                "",
                                text: Binding(
                                    get: { section.name },
                                    set: { name in
                                        model.updateSection(section.id) { $0.name = name }
                                    })
                            )
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                            Button {
                                model.focus(section: section)
                            } label: {
                                Image(systemName: "scope")
                            }
                            .buttonStyle(.borderless)
                            .help(Loc.t("Work on this section"))
                            Button(role: .destructive) {
                                model.removeSection(section.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .help(Loc.t("Remove this section"))
                        }
                        // Typed, not stepped: a section that starts at bar 33 is quicker to say
                        // than to click to.
                        HStack(spacing: 4) {
                            Text("bar").font(.system(size: 9))
                            TextField(
                                "",
                                value: Binding(
                                    get: { section.startBar },
                                    set: { bar in
                                        model.updateSection(section.id) {
                                            $0.startBar = max(1, bar)
                                        }
                                    }), format: .number
                            )
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 46)
                            .font(.system(size: 9))
                            Text("bars").font(.system(size: 9))
                            TextField(
                                "",
                                value: Binding(
                                    get: { section.bars },
                                    set: { bars in
                                        model.updateSection(section.id) {
                                            $0.bars = max(1, bars)
                                        }
                                    }), format: .number
                            )
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 46)
                            .font(.system(size: 9))
                        }
                    }
                }
                Button {
                    model.addSection()
                } label: {
                    Label(Loc.t("Add a section"), systemImage: "plus")
                }
                .buttonStyle(.borderless)
            }

            Section(Loc.t("Takes")) {
                if project.takes.isEmpty {
                    Text("Every generation is kept here, so two can be compared.")
                        .font(.caption)
                        .foregroundStyle(A11y.secondary)
                }
                ForEach(project.takes.reversed()) { take in
                    HStack(spacing: 6) {
                        Image(
                            systemName: take.file == project.audioFile
                                ? "speaker.wave.2.fill" : "waveform"
                        )
                        .foregroundStyle(
                            take.file == project.audioFile ? Color.accentColor : A11y.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(take.createdAt.formatted(date: .omitted, time: .shortened))
                            Text(String(format: "%.1f s", take.seconds))
                                .font(.caption2)
                                .foregroundStyle(A11y.secondary)
                        }
                        Spacer()
                        Button {
                            model.starTake(take.id)
                        } label: {
                            Image(systemName: take.starred ? "star.fill" : "star")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(take.starred ? A11y.star : A11y.secondary)
                        .help("Star the take worth keeping")
                        Button {
                            model.selectTake(take.id)
                        } label: {
                            Image(systemName: "play.circle")
                        }
                        .buttonStyle(.borderless)
                        .disabled(take.file == project.audioFile || model.activity.isBusy)
                        Button {
                            model.deleteTake(take.id)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .disabled(take.file == project.audioFile || model.activity.isBusy)
                    }
                }
                if let take = project.takes.first(where: \.starred) ?? project.takes.last,
                    take.session != nil
                {
                    let bar = max(
                        1,
                        Int(
                            project.arrangement.playhead
                                / (60 / max(1, project.score.tempoBPM)
                                    * Double(max(1, project.score.beatsPerBar)))) + 1)
                    Button {
                        model.retakeFrom(bar: bar)
                    } label: {
                        Label(
                            String(format: Loc.t("Redo from bar %d"), bar),
                            systemImage: "arrow.uturn.backward")
                    }
                    .help(Loc.t("Keeps the take's opening and writes the rest again"))
                }
                if project.takes.count > 1 {
                    Button {
                        model.swapTake()
                    } label: {
                        Label("Switch take (A/B)", systemImage: "arrow.left.arrow.right")
                    }
                    .disabled(model.activity.isBusy)
                    Button {
                        comparingTakes = true
                    } label: {
                        Label("Compare takes…", systemImage: "rectangle.split.2x1")
                    }
                    if project.takes.contains(where: \.starred) {
                        Button {
                            model.keepStarredTake()
                        } label: {
                            Label(
                                "Keep the starred take, delete the rest",
                                systemImage: "star.circle.fill")
                        }
                        .disabled(model.activity.isBusy)
                    }
                }
                if project.audioFile != nil {
                    Stepper(
                        value: $model.keepSeconds,
                        in: 1...max(2, (model.playbackSeconds ?? 2).rounded())
                    ) {
                        Text(String(format: "Keep the first %.0f s", model.keepSeconds))
                    }
                    Button {
                        model.regenerate(from: model.keepSeconds)
                    } label: {
                        Label("Regenerate from that point", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.activity.isBusy)
                }
            }

            Section("Export") {
                Picker("Format", selection: $model.exportFormat) {
                    ForEach(ExportFormat.allCases) { format in
                        Text(format.label).tag(format)
                    }
                }
                Button {
                    exportMix()
                } label: {
                    Label("Export the mix…", systemImage: "square.and.arrow.up")
                }
                .disabled(project.arrangement.isEmpty)
                Button {
                    model.separateStems()
                } label: {
                    Label("Split into stems", systemImage: "square.split.2x2")
                }
                .disabled(project.audioFile == nil || model.activity.isBusy)
                Button {
                    exportStems()
                } label: {
                    Label("Stems and a REAPER project…", systemImage: "shippingbox")
                }
                .disabled(project.arrangement.isEmpty)
                Button {
                    pickCover()
                } label: {
                    Label(
                        project.coverFile == nil ? "Add a cover…" : "Change the cover…",
                        systemImage: "photo")
                }
                Button {
                    model.drawCover()
                } label: {
                    Label("Draw a cover from the title", systemImage: "paintbrush")
                }
                Button {
                    exportReaper()
                } label: {
                    Label("Export a REAPER project…", systemImage: "waveform.path.ecg")
                }
                .disabled(project.arrangement.isEmpty)
                Button {
                    exportDawProject()
                } label: {
                    Label("Export a DAWproject…", systemImage: "square.stack.3d.up")
                }
                .disabled(project.arrangement.isEmpty)
                Button {
                    model.detectProjectTempo()
                } label: {
                    Label("Detect the tempo", systemImage: "metronome")
                }
                .disabled(project.audioFile == nil)
                Button {
                    model.detectKey()
                } label: {
                    Label("Detect the key", systemImage: "music.quarternote.3")
                }
                .disabled(project.audioFile == nil)
            }

            Section(Loc.t("Cover")) {
                Button {
                    showCoverStudio = true
                } label: {
                    Label(Loc.t("Cover studio"), systemImage: "rectangle.3.group")
                }
                .help(Loc.t("Every design in one window, with the cover shown before it is saved"))
                Picker(Loc.t("Design"), selection: coverLayoutBinding) {
                    ForEach(CoverStudio.Layout.all) { layout in
                        Text(layout.label).tag(layout)
                    }
                }
                Picker(Loc.t("Type"), selection: coverFaceBinding) {
                    ForEach(CoverStudio.Face.allCases) { face in
                        Text(face.label).tag(face)
                    }
                }
                TextField(Loc.t("Who it is by"), text: artistBinding)
                // A labelled button rather than a Toggle, like the live-listen switch: a Form's
                // Toggle reads only as a line of text to the accessibility tree.
                Button {
                    model.autoCover.toggle()
                } label: {
                    Label(
                        model.autoCover
                            ? Loc.t("Draw the cover when a song is generated")
                            : Loc.t("Do not draw a cover when a song is generated"),
                        systemImage: model.autoCover ? "photo.badge.checkmark" : "photo")
                }
                .help(Loc.t("One choice for every song, drawn right after the engine finishes"))
                Button {
                    model.drawCover()
                } label: {
                    Label(Loc.t("Draw the cover"), systemImage: "paintbrush")
                }
                Text(Loc.t("The cover is drawn from the title, so a song keeps the same one."))
                    .font(.caption)
                    .foregroundStyle(A11y.secondary)
            }

            Section(Loc.t("Settings")) {
                Picker(Loc.t("Type"), selection: $model.uiLanguage) {
                    ForEach(Language.allCases) { language in
                        Text(language.label).tag(language)
                    }
                }
                .pickerStyle(.segmented)
                Text("The screen's language. The song keeps the language it is written in.")
                    .font(.caption)
                    .foregroundStyle(A11y.secondary)
            }

            Section("Chords") {
                HStack {
                    Text("Bar \(model.barUnderPlayhead + 1)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(A11y.secondary)
                    Spacer()
                    Button {
                        model.player.seek(
                            to: max(0, model.barUnderPlayhead - 1) * 4 * project.score.ppq)
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .buttonStyle(.borderless)
                    Button {
                        model.player.seek(to: (model.barUnderPlayhead + 1) * 4 * project.score.ppq)
                    } label: {
                        Image(systemName: "chevron.right")
                    }
                    .buttonStyle(.borderless)
                }
                TextField("Am", text: chordBinding)
                Button(Loc.t("Clear this bar")) {
                    model.mutateScore { $0.chords[model.barUnderPlayhead] = nil }
                }
                .disabled(project.score.chords[model.barUnderPlayhead] == nil)
                Text("A bar left blank carries on the chord before it.")
                    .font(.caption)
                    .foregroundStyle(A11y.secondary)
            }

            Section(Loc.t("Key")) {
                TextField("A minor", text: keyBinding)
                Text("Sent with the prompt, and shown on the sheet.")
                    .font(.caption)
                    .foregroundStyle(A11y.secondary)
            }

            Section(Loc.t("Prompt")) {
                Button {
                    model.writePrompt(from: project.title)
                } label: {
                    Label("Write the prompt from the title", systemImage: "text.bubble")
                }
                .disabled(model.activity.isBusy)
                Button {
                    model.suggestTitle()
                } label: {
                    Label("Name it from the words", systemImage: "textformat")
                }
                .help("Takes the line the lyrics return to most often")
            }
        }
        .formStyle(.grouped)
        .onAppear { bars = project.score.barCount }
        .sheet(isPresented: $showMIDIPanel) { MidiPanelView(model: model) }
        .sheet(isPresented: $showCoverStudio) { CoverStudioView(model: model) }
    }

    private var inputName: String? {
        project.settings.inputFile ?? project.sourceAudio
    }

    private var keyBinding: Binding<String> {
        Binding(
            get: { model.project?.key ?? project.key },
            set: { value in model.update { $0.key = value } }
        )
    }

    private var chordBinding: Binding<String> {
        Binding(
            get: { model.project?.score.chords[model.barUnderPlayhead] ?? "" },
            set: { value in
                let bar = model.barUnderPlayhead
                let chord = value.trimmingCharacters(in: .whitespaces)
                model.mutateScore { $0.chords[bar] = chord.isEmpty ? nil : chord }
            }
        )
    }

    private var coverLayoutBinding: Binding<CoverStudio.Layout> {
        Binding(
            get: { model.coverLayout },
            set: { model.coverLayout = $0 }
        )
    }

    private var coverFaceBinding: Binding<CoverStudio.Face> {
        Binding(
            get: { model.coverFace },
            set: { model.coverFace = $0 }
        )
    }

    private var artistBinding: Binding<String> {
        Binding(
            get: { model.artistName },
            set: { model.artistName = $0 }
        )
    }

    private var backendBinding: Binding<GenerationBackend> {
        Binding(
            get: { model.project?.settings.backend ?? project.settings.backend },
            set: { value in model.updateSettings { $0.backend = value } }
        )
    }

    private var sourceBinding: Binding<GenerationSource> {
        Binding(
            get: { model.project?.settings.source ?? project.settings.source },
            set: { value in model.updateSettings { $0.source = value } }
        )
    }

    private var singNotesBinding: Binding<Bool> {
        Binding(
            get: { model.project?.settings.singNotes ?? project.settings.singNotes },
            set: { value in model.updateSettings { $0.singNotes = value } }
        )
    }

    private var yueCotBinding: Binding<YueCotMode> {
        Binding(
            get: { model.project?.settings.yueCot ?? project.settings.yueCot },
            set: { value in model.updateSettings { $0.yueCot = value } }
        )
    }

    private var magentaRoleBinding: Binding<MagentaRole?> {
        Binding(
            get: { model.project?.settings.magentaRole ?? project.settings.magentaRole },
            set: { value in model.updateSettings { $0.magentaRole = value } }
        )
    }

    private var secondsBinding: Binding<Double?> {
        Binding(
            get: { model.project?.settings.seconds ?? project.settings.seconds },
            set: { value in model.updateSettings { $0.seconds = value } }
        )
    }

    private var barsBinding: Binding<Int?> {
        Binding(
            get: { model.project?.settings.bars ?? project.settings.bars },
            set: { value in model.updateSettings { $0.bars = value } }
        )
    }

    private var loopBinding: Binding<Bool> {
        Binding(
            get: { model.project?.settings.loop ?? project.settings.loop },
            set: { value in model.updateSettings { $0.loop = value } }
        )
    }

    private var transcribeBinding: Binding<Bool> {
        Binding(
            get: { model.project?.settings.transcribeAfter ?? project.settings.transcribeAfter },
            set: { value in model.updateSettings { $0.transcribeAfter = value } }
        )
    }

    private var qualityBinding: Binding<Quality> {
        Binding(
            get: { model.project?.settings.quality ?? project.settings.quality },
            set: { value in model.updateSettings { $0.quality = value } }
        )
    }

    /// The engine's own step count; the slider shows the evaluated default until it is touched.
    private var stepsBinding: Binding<Int> {
        Binding(
            get: { model.project?.settings.steps ?? 15 },
            set: { value in model.updateSettings { $0.steps = value } }
        )
    }

    private var cfgBinding: Binding<Double> {
        Binding(
            get: { model.project?.settings.cfgScale ?? 1 },
            set: { value in model.updateSettings { $0.cfgScale = value } }
        )
    }

    private var takesBinding: Binding<Int> {
        Binding(
            get: { model.project?.settings.takes ?? project.settings.takes },
            set: { value in model.updateSettings { $0.takes = value } }
        )
    }

    private var segmentsBinding: Binding<Int> {
        Binding(
            get: { model.project?.settings.segments ?? project.settings.segments },
            set: { value in model.updateSettings { $0.segments = value } }
        )
    }

    private var crossfadeBinding: Binding<Double> {
        Binding(
            get: { model.project?.settings.crossfade ?? project.settings.crossfade },
            set: { value in model.updateSettings { $0.crossfade = value } }
        )
    }

    private var placementBinding: Binding<Placement> {
        Binding(
            get: { model.project?.settings.placement ?? project.settings.placement },
            set: { value in model.updateSettings { $0.placement = value } }
        )
    }

    private var repeatBinding: Binding<Bool> {
        Binding(
            get: { model.project?.settings.repeatToSource ?? project.settings.repeatToSource },
            set: { value in model.updateSettings { $0.repeatToSource = value } }
        )
    }

    /// What would go wrong if this score were sung, with a way to jump to each spot.
    private func checksList(_ project: Project) -> some View {
        let issues = ScoreCheck.issues(in: project.score, backend: project.settings.backend)
        let problems = issues.filter { $0.severity == .problem }.count
        return Group {
            HStack(spacing: 6) {
                Image(systemName: problems > 0 ? "exclamationmark.triangle.fill" : "checkmark.seal")
                    .foregroundStyle(problems > 0 ? A11y.warning : A11y.secondary)
                Text(
                    problems > 0
                        ? "\(problems) problem\(problems == 1 ? "" : "s") to fix"
                        : "Ready to sing"
                )
                .font(.caption)
                Spacer()
            }
            ForEach(issues) { issue in
                Button {
                    guard let bar = issue.bar else { return }
                    model.player.seek(to: bar * 4 * project.score.ppq)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Image(
                            systemName: issue.severity == .problem
                                ? "exclamationmark.triangle" : "checkmark.circle")
                        Text(issue.message)
                        if let bar = issue.bar {
                            Spacer()
                            Text("bar \(bar + 1)")
                                .foregroundStyle(A11y.secondary)
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(
                        issue.severity == .problem ? A11y.warning : A11y.secondary)
                }
                .buttonStyle(.plain)
                .disabled(issue.bar == nil)
            }
        }
    }

    private func importMIDI() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.midi]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { model.importMIDI(url) }
    }

    private func exportMIDI() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.midi]
        panel.nameFieldStringValue = "\(project.title).mid"
        if panel.runModal() == .OK, let url = panel.url { model.exportMIDI(to: url) }
    }

    private func exportScore(as format: ScoreExport.Format) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(project.title).\(format.fileExtension)"
        if panel.runModal() == .OK, let url = panel.url {
            model.exportScore(as: format, to: url)
        }
    }

    private func exportDawProject() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(project.title).dawproject"
        panel.message = "Open the arrangement in Bitwig, Studio One or Cubase"
        if panel.runModal() == .OK, let url = panel.url { model.exportDawProject(to: url) }
    }

    private func exportReaper() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(project.title).rpp"
        panel.message = "Open the arrangement in a DAW"
        if panel.runModal() == .OK, let url = panel.url { model.exportReaperProject(to: url) }
    }

    private func importABC() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText]
        panel.message = "Choose an ABC tune"
        if panel.runModal() == .OK, let url = panel.url { model.importABC(url) }
    }

    private func pickCover() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { model.setCover(url) }
    }

    /// The four stems a mix is built from: split them, hear one on its own, send one out.
    /// A big change of the words is said; the words and the style both changing set the notes aside.
    @ViewBuilder private var notesDriftLine: some View {
        if model.asideScore != nil {
            Text(Loc.t("The words and the style both changed, so the notes were set aside."))
                .font(.caption)
                .foregroundStyle(A11y.warning)
            Button(Loc.t("Bring the notes back")) { model.bringNotesBack() }
                .help(Loc.t("Puts the notes back where they were"))
        } else if model.notesChange == .drift {
            Text(Loc.t("The words changed a lot since these notes were made."))
                .font(.caption)
                .foregroundStyle(A11y.warning)
            Button(Loc.t("Keep these notes")) { model.keepNotes() }
                .help(Loc.t("Says the notes fit the words as they are now"))
        }
    }

    @ViewBuilder private var stemsSection: some View {
        let stems = model.stemsOnDisk
        if stems.isEmpty {
            Button("Split into 4 stems") { model.separateStems() }
                .disabled(model.activity != .idle)
            Text("Demucs writes vocals, drums, bass and other, each on its own lane.")
                .font(.caption)
                .foregroundStyle(A11y.secondary)
        } else {
            ForEach(StemSplitter.Stem.allCases) { stem in
                HStack {
                    Text(stem.label)
                    Spacer()
                    Button {
                        model.audition(stem)
                    } label: {
                        Image(systemName: "play.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Hear this stem on its own")
                    .disabled(stems[stem] == nil)
                    Button {
                        exportStem(stem)
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .buttonStyle(.borderless)
                    .help("Write this stem out")
                    .disabled(stems[stem] == nil)
                }
            }
            Button("Hand off to REAPER (zip)…") { exportStems() }
            Button("Remove the stems", role: .destructive) { model.deleteStems() }
        }
        if case .separating = model.activity {
            Button("Stop splitting") { model.cancelStems() }
        }
    }

    private func exportStem(_ stem: StemSplitter.Stem) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.audio]
        panel.nameFieldStringValue = "\(project.title) \(stem.label).wav"
        panel.message = "Save this stem on its own"
        if panel.runModal() == .OK, let url = panel.url { model.exportStem(stem, to: url) }
    }

    private func exportStems() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = "\(project.title) stems.zip"
        panel.message = "Every lane as its own file, plus a REAPER project"
        if panel.runModal() == .OK, let url = panel.url { model.exportStemsZip(to: url) }
    }

    private func exportMix() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.audio]
        panel.nameFieldStringValue =
            "\(project.title).\(model.exportFormat.fileExtension)"
        panel.message = "Save the mix with its tags and cover"
        if panel.runModal() == .OK, let url = panel.url { model.exportMix(to: url) }
    }
}

/// Asks which parts of a MIDI file to bring in, so a drum part is not forced into the score.
private struct MidiTrackChoice: View {
    let pending: AppModel.PendingMIDI
    let apply: (Set<UUID>, Int, Int?) -> Void

    @State private var chosen: Set<UUID> = []
    @State private var octaves = 0
    @State private var tempo = 0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(Loc.t("Which parts of this file?"))
                .font(.headline)
            Text(pending.url.lastPathComponent)
                .font(.caption)
                .foregroundStyle(A11y.secondary)
            List(pending.score.tracks) { track in
                Toggle(isOn: chosenBinding(track.id)) {
                    Text("\(track.name) — \(track.notes.count) notes")
                }
            }
            .frame(minHeight: 180)
            // A transcription is often written an octave above the sung pitch, at a nominal
            // 120 BPM, so both are corrected before the notes land in the score.
            HStack {
                Stepper(value: $octaves, in: -3...3) {
                    let sign = octaves > 0 ? "+" : ""
                    Text(
                        "\(Loc.t("Octave")) \(sign)\(octaves) · \(octaves * 12) \(Loc.t("semitones"))"
                    )
                    .monospacedDigit()
                }
                Spacer()
                Text(Loc.t("Tempo"))
                TextField("", value: $tempo, format: .number)
                    .frame(width: 56)
                    .multilineTextAlignment(.trailing)
                Text("BPM").font(.caption).foregroundStyle(A11y.secondary)
            }
            .controlSize(.small)
            HStack {
                Button(Loc.t("All of them")) { apply([], octaves, tempo) }
                Spacer()
                Button(Loc.t("Import the chosen")) { apply(chosen, octaves, tempo) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(chosen.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 420)
        .onAppear {
            chosen = Set(pending.score.tracks.map(\.id))
            tempo = Int(pending.score.tempoBPM.rounded())
        }
    }

    private func chosenBinding(_ id: UUID) -> Binding<Bool> {
        Binding(
            get: { chosen.contains(id) },
            set: { on in
                if on { chosen.insert(id) } else { chosen.remove(id) }
            })
    }
}
