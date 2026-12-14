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
    @State private var choosingInput = false
    @State private var barsToFix = 0

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            transport
            Divider()
            HStack(spacing: 0) {
                trackList
                Divider()
                PianoRollView(
                    score: binding(\.score),
                    trackID: model.selectedTrack,
                    selectedNote: $model.selectedNote,
                    player: model.player
                )
            }
            Divider()
            logView
        }
        .toolbar { toolbar }
        .inspector(isPresented: $showInspector) {
            GenerationInspector(model: model, project: project)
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
        .onAppear { barsToFix = project.score.barCount }
    }

    /// A binding into the open project, written back through the model so it is saved.
    private func binding<T>(_ keyPath: WritableKeyPath<Project, T>) -> Binding<T> {
        Binding(
            get: { model.project?[keyPath: keyPath] ?? project[keyPath: keyPath] },
            set: { value in model.update { $0[keyPath: keyPath] = value } }
        )
    }

    // MARK: Sections

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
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
                        Label("Open audio", systemImage: "waveform")
                    }
                    .help("Open the rendered song in a player")
                }
            }
            TextField(
                "Describe the song: genre, instruments, mood, tempo", text: binding(\.prompt),
                axis: .vertical
            )
            .textFieldStyle(.roundedBorder)
            .lineLimit(1...3)
            HStack(alignment: .top) {
                TextField(
                    "Lyrics (optional, blank for instrumental)", text: binding(\.lyrics),
                    axis: .vertical
                )
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...4)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Tempo").font(.caption).foregroundStyle(.secondary)
                        TextField(
                            "BPM", value: binding(\.score.tempoBPM),
                            format: .number.precision(.fractionLength(0...2))
                        )
                        .frame(width: 70)
                        .textFieldStyle(.roundedBorder)
                    }
                    HStack {
                        Text("Seed").font(.caption).foregroundStyle(.secondary)
                        TextField("random", value: binding(\.seed), format: .number)
                            .frame(width: 70)
                            .textFieldStyle(.roundedBorder)
                    }
                }
            }
        }
        .padding(12)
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
            .help("Play or pause the score")
            .keyboardShortcut(.space, modifiers: [])

            Button {
                model.player.rewind()
            } label: {
                Image(systemName: "backward.end.fill")
            }
            .buttonStyle(.borderless)
            .help("Back to the start")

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
                .foregroundStyle(.secondary)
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
                    .foregroundStyle(.secondary)
            } else {
                Text("←/→ a beat · shift a bar · click the ruler to seek")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            Text("\(project.score.tracks.count) tracks · \(project.score.noteCount) notes")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.03))
    }

    private var selectedNote: Note? {
        guard let id = model.selectedNote else { return nil }
        return project.score.tracks.flatMap(\.notes).first { $0.id == id }
    }

    private var trackList: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Tracks").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(8)
            List(selection: $model.selectedTrack) {
                ForEach(project.score.tracks) { track in
                    HStack {
                        Text(track.name).lineLimit(1)
                        Spacer()
                        Text("\(track.notes.count)").font(.caption2).foregroundStyle(.secondary)
                    }
                    .tag(track.id)
                }
            }
            .listStyle(.sidebar)
            .frame(width: 168)
        }
    }

    private var logView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(model.log.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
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
                    Label("Generate", systemImage: "sparkles")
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
                    Label("Transcribe", systemImage: "pianokeys")
                }
                .disabled(project.audioFile == nil || !model.paths.hasMuscriptor)
                .help(
                    model.paths.hasMuscriptor
                        ? "MuScriptor turns the audio into editable MIDI"
                        : "MuScriptor's weights are gated on Hugging Face: accept the license, then run backend/setup.sh"
                )
            case .generating, .transcribing:
                ProgressView().controlSize(.small)
                Button("Cancel", role: .destructive) { model.cancel() }
            }
            Button {
                chooseInput()
            } label: {
                Label("Add input", systemImage: "square.and.arrow.down")
            }
            .help("Use a picture, a recording or a MIDI file as the source")
            Button {
                exportMIDI()
            } label: {
                Label("Export MIDI", systemImage: "square.and.arrow.up")
            }
            .disabled(project.score.tracks.isEmpty)
            .help("Write a Standard MIDI File that Logic Pro opens")
            Toggle(isOn: $showInspector) {
                Label("Settings", systemImage: "slider.horizontal.3")
            }
            .toggleStyle(.button)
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

    @State private var bars = 16

    var body: some View {
        Form {
            Section("Source") {
                Picker("Make it from", selection: sourceBinding) {
                    ForEach(GenerationSource.allCases) { source in
                        Text(source.label).tag(source)
                    }
                }
                .pickerStyle(.inline)
                Text(project.settings.source.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let name = inputName {
                    LabeledContent("File") {
                        Text(name).lineLimit(1).truncationMode(.middle)
                    }
                }
            }

            Section("Length") {
                HStack {
                    Text("Seconds")
                    TextField(
                        "auto", value: secondsBinding,
                        format: .number.precision(.fractionLength(0...1))
                    )
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
                }
                HStack {
                    Text("Bars")
                    TextField("auto", value: barsBinding, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 80)
                }
                HStack {
                    Text("Fix length")
                    TextField("bars", value: $bars, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 60)
                    Button("Apply") {
                        model.fixDuration(bars: bars)
                    }
                    .help("Trim the score to this many bars and use it for the next generation")
                }
            }

            Section("Shape") {
                Toggle("Seamless loop", isOn: loopBinding)
                    .help("Fold the tail into the head so the song repeats without a seam")
                Stepper(value: segmentsBinding, in: 1...8) {
                    Text("Segments: \(project.settings.segments)")
                }
                .help("Generate in pieces and stitch them, for a long song")
                HStack {
                    Text("Crossfade")
                    TextField(
                        "s", value: crossfadeBinding, format: .number.precision(.fractionLength(2))
                    )
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 60)
                    Text("s").foregroundStyle(.secondary)
                }
            }

            if project.settings.source == .audio {
                Section("Against the recording") {
                    Picker("Place", selection: placementBinding) {
                        ForEach(Placement.allCases) { placement in
                            Text(placement.label).tag(placement)
                        }
                    }
                    Toggle("Repeat to cover it", isOn: repeatBinding)
                        .help("Loop the new part until it is as long as the recording")
                }
            }

            Section("MIDI") {
                Button("Import MIDI…") { importMIDI() }
                Button("Export MIDI for Logic…") { exportMIDI() }
                    .disabled(project.score.tracks.isEmpty)
            }
        }
        .formStyle(.grouped)
        .onAppear { bars = project.score.barCount }
    }

    private var inputName: String? {
        project.settings.inputFile ?? project.sourceAudio
    }

    private var sourceBinding: Binding<GenerationSource> {
        Binding(
            get: { model.project?.settings.source ?? project.settings.source },
            set: { value in model.updateSettings { $0.source = value } }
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
}
