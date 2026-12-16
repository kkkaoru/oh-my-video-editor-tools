import AVFoundation
import AppKit
import Foundation
import MusicGenerateCore
import Observation

/// The app's single source of UI state: the library, the open project, the transport, the
/// arrangement, and every long-running model step.
@MainActor
@Observable
public final class AppModel {
    public enum Activity: Equatable {
        case idle
        case generating
        case transcribing
        case arranging
        case separating
        case writing
        case failed(String)

        public var isBusy: Bool {
            switch self {
            case .generating, .transcribing, .arranging, .separating, .writing: true
            case .idle, .failed: false
            }
        }

        public var label: String? {
            switch self {
            case .generating: "Generating…"
            case .transcribing: "Transcribing…"
            case .arranging: "Arranging…"
            case .separating: "Splitting stems…"
            case .writing: "Writing…"
            case .idle, .failed: nil
            }
        }
    }

    /// The defaults hold the choices that outlive a song: the cover design, the artist name.
    private let defaults = UserDefaults.standard

    /// Where the interpreter and the weights are; replaced when the user picks another folder.
    public private(set) var paths: RuntimePaths
    public let store: ProjectStore
    /// The stem being auditioned, kept so the next audition can stop it.
    private var auditionPlayer: AVAudioPlayer?
    /// Plays a song while the engine is still writing it.
    private var livePlayer = LiveListenPlayer()
    /// True while a generation is being heard as it is written, for the header to say so.
    public var liveListening = false
    private var runner: EngineRunner
    private var builder: SongBuilder
    private var arranger: Arranger
    private var splitter: StemSplitter
    private var assistant: PromptAssistant

    public var projects: [Project] = []
    /// Songs waiting for the engine. Persisted, so quitting the app does not lose them.
    public var queue = GenerationQueue.load()
    public var selection: UUID?
    public var project: Project?
    public var activity: Activity = .idle
    public var log: [String] = []
    /// What the running step is doing, and how far it has got, for the toolbar.
    public var stepDetail: String?
    public var stepFraction: Double?
    private var stepStarted: Date?
    public var selectedTrack: UUID?
    public var selectedNote: UUID?
    /// The piano roll's sound and playhead.
    public let player = ScorePlayer()
    /// The DAW's own transport, which plays the rendered arrangement.
    public let timelinePlayer = TimelinePlayer()
    /// The song being listened to from the library list, kept here rather than in the list so the
    /// editor and the list share one playing state and one stop.
    public let libraryPlayer = LibraryPlayer()

    /// Only one thing is heard at a time: starting a transport silences the others, so the editor
    /// and the library can never play two songs over each other.
    public enum Transport { case score, timeline, library, part }

    public func pausePlayback(except keep: Transport) {
        if keep != .score { player.pause() }
        if keep != .timeline { timelinePlayer.pause() }
        if keep != .library { libraryPlayer.stop() }
        stopAudition()
    }

    /// Saved form settings, shared by every song.
    public var presets = PresetStore.load()
    /// Memory the machine has left, refreshed when the engine state changes.
    public var status = SystemStatus.read()
    /// Simple hides the fine settings; Detailed shows every field. Only the form's depth changes.
    public var detailedForm = false

    // Library browsing
    public var filter: LibraryFilter = .all
    public var sort: LibrarySort = .newest
    public var search = ""
    public var collection: String?
    public var tag: String?
    public var selectedProjects: Set<UUID> = []
    /// Clips taken off the timeline since the last restore, newest last.
    public var clipTrash = ClipTrash()

    // Arranger and export controls the inspector binds to.
    public var arrangerTask: Arranger.Task = .addPart
    public var arrangerPart: Arranger.Part = .drums
    public var arrangerSeconds: Double = 16
    /// How many takes of one arranger request to make; each lands on its own lane so the best is kept.
    public var arrangerVariants = 1
    public var exportFormat: ExportFormat = .mp3 {
        didSet { UserDefaults.standard.set(exportFormat.rawValue, forKey: "exportFormat") }
    }
    public var stemProgress: [String] = []
    /// The language the screen is written in. Saved, and applied to `Loc` when it changes.
    public var uiLanguage: Language = Loc.language {
        didSet {
            Loc.language = uiLanguage
            UserDefaults.standard.set(uiLanguage.rawValue, forKey: "uiLanguage")
        }
    }

    /// LoRA sets: gathered recordings and the word that calls the sound back.
    public let loraStore = LoraStore()
    public var loraDatasets: [LoraDataset] = []
    public var loraName = ""
    public var loraTrigger = ""

    /// Which lane and clip the keyboard acts on, kept here so menu commands can reach them.
    public var selectedLaneID: UUID?
    public var selectedClipID: UUID?

    public var sampleKind: SampleMaker.Kind = .oneShot
    /// How many samples one press makes, so there is a choice to keep.
    public var sampleVariants = 1
    /// How long a one-shot or a texture is asked to be; a loop takes its length from the bars.
    public var sampleSeconds = 2.0
    public var sampleBars: Int = 2
    public var sampleDescription = ""
    /// Takes: compare two side by side, and how much of the current take to keep.
    public var compareTakes = false
    public var keepSeconds: Double = 8
    /// Undo and redo hold whole project snapshots: an edit is a small JSON document, so the
    /// simplest thing that cannot drift out of step is to keep the document.
    public private(set) var undoStack: [Project] = []
    public private(set) var redoStack: [Project] = []
    private var lastEdit = Date.distantPast

    /// A connected keyboard, and the notes it is holding, so a melody can be played in.
    public let midiInput = MidiInput()
    public var midiInputReady = false
    private var heldNotes: [Int: Int] = [:]
    /// Length of the take being listened to, so the keep slider cannot run past it.
    public var playbackSeconds: Double? {
        project.flatMap { store.audioURL(for: $0) }.flatMap { try? AudioAssembly.read($0) }
            .map { AudioAssembly.seconds($0) }
    }

    public init(paths: RuntimePaths = RuntimePaths()) {
        self.paths = paths
        self.store = ProjectStore()
        let runner = EngineRunner(paths: paths)
        self.runner = runner
        self.builder = SongBuilder(runner: runner)
        self.arranger = Arranger(runner: runner, paths: paths)
        self.splitter = StemSplitter(paths: paths)
        self.assistant = PromptAssistant(paths: paths)
        let saved = UserDefaults.standard.string(forKey: "uiLanguage") ?? ""
        let language = Language(rawValue: saved) ?? .english
        Loc.language = language
        uiLanguage = language
        exportFormat =
            ExportFormat(rawValue: UserDefaults.standard.string(forKey: "exportFormat") ?? "")
            ?? .mp3
        liveListen = UserDefaults.standard.bool(forKey: "liveListenWhileGenerating")
        autoCover = UserDefaults.standard.bool(forKey: "autoCoverAfterGenerating")
        reload()
        loraDatasets = loraStore.list()
        if let first = projects.first {
            selection = first.id
            project = first
            selectedTrack = first.score.tracks.first?.id
            player.score = first.score
            notesBase = NotesDrift.Text(lyrics: first.lyrics, style: first.prompt)
        }
        // A debug launch opens the MIDI part picker without driving the file panel.
        if let path = ProcessInfo.processInfo.environment["MGE_IMPORT_MIDI"] {
            importMIDI(URL(fileURLWithPath: path))
        }
        // Writes the first song out, so the download path can be reached without a context menu.
        if let raw = ProcessInfo.processInfo.environment["MGE_DOWNLOAD"],
            let format = ExportFormat(rawValue: raw),
            let first = projects.first
        {
            download(first.id, as: format)
        }
        // Starts a new song on the first one's brief, so "reuse" can be reached without a context menu.
        if ProcessInfo.processInfo.environment["MGE_REUSE"] != nil, let first = projects.first {
            reuse(first.id)
        }
        // Draws a cover for every song, so the bulk run can be reached without ticking rows.
        if ProcessInfo.processInfo.environment["MGE_BULK_COVER"] != nil {
            selectedProjects = Set(projects.map(\.id))
            bulkDrawCovers()
        }
        // And takes a clip off the timeline, so the put-back button can be reached without a click.
        if ProcessInfo.processInfo.environment["MGE_DELETE_CLIP"] != nil,
            let lane = project?.arrangement.lanes.first,
            let clip = lane.clips.first
        {
            removeClip(clip.id, from: lane.id)
        }
        // Turns on "sing these notes", so the wordless-score path can be reached without a click
        // (an AX press on a Form toggle does not reach the binding).
        if ProcessInfo.processInfo.environment["MGE_SING_NOTES"] != nil {
            updateSettings { $0.singNotes = true }
        }
        // Writes the stems zip out, so the DAW hand-off can be reached without a save panel.
        if let path = ProcessInfo.processInfo.environment["MGE_EXPORT_STEMS"] {
            exportStemsZip(to: URL(fileURLWithPath: path))
        }
        // Composes the whole song from one phrase, so the model pass can be reached without
        // typing into the inspector's idea field.
        if let idea = ProcessInfo.processInfo.environment["MGE_COMPOSE_IDEA"], !idea.isEmpty {
            composeFromIdea(idea)
        }
    }

    // MARK: Library

    /// The songs the sidebar shows, after the filter, the search, the collection and the dates.
    public var visibleProjects: [Project] {
        LibraryQuery.apply(
            projects, filter: filter, search: search, collection: collection, tag: tag, sort: sort,
            from: dateFrom, to: dateTo)
    }

    /// The day range the library is narrowed to; nil on either side means "no bound there".
    public var dateFrom: Date?
    public var dateTo: Date?

    /// Sets both bounds from a preset, the way the date buttons in the library work.
    public func applyDatePreset(_ preset: LibraryDatePreset) {
        let days = preset.days()
        dateFrom = days?.from
        dateTo = days?.to
    }

    public func clearDateFilter() {
        dateFrom = nil
        dateTo = nil
    }

    public var collections: [String] { LibraryQuery.collections(in: projects) }
    public var tags: [String] { LibraryQuery.tags(in: projects) }
    public var trashCount: Int { projects.count(where: { $0.library.isTrashed }) }

    /// The engines' state, filled by `probeEngines()`.
    ///
    /// Probing runs the interpreter out of the runtime folder, which is on a removable volume:
    /// macOS asks for permission the first time anything there is read, and does not reliably
    /// keep the answer, so the app asks nothing at launch and only looks when told to.
    public private(set) var probedStatuses: [BackendStatus] = []
    public private(set) var muscriptorReady: Bool?
    /// Set once a probe has run, so the UI can say "not checked" instead of guessing.
    public var hasProbed: Bool { !probedStatuses.isEmpty }

    public var backendStatuses: [BackendStatus] {
        probedStatuses
    }

    /// Reads the runtime folder and records what each engine has. Touches the volume on purpose.
    public func probeEngines() {
        guard activity == .idle else { return }
        beginStep("Checking the engine folder")
        let fresh = RuntimePaths(runtimeRoot: paths.runtimeRoot)
        probedStatuses = fresh.backendStatuses
        muscriptorReady = fresh.hasMuscriptor
        endStep()
        log.append(
            "engines: "
                + probedStatuses.map {
                    "\($0.backend.label) \($0.isAvailable ? "ready" : "missing")"
                }
                .joined(separator: ", "))
    }

    public var runtimeReady: Bool {
        guard hasProbed else { return true }
        return statusForCurrentEngine?.isAvailable ?? true
    }

    private var statusForCurrentEngine: BackendStatus? {
        let backend = project?.settings.backend ?? .aceMusicFlash
        return probedStatuses.first { $0.backend == backend }
    }

    /// Asks for the folder that holds `venv` and `models` and uses it from now on.
    ///
    /// A folder picked in a panel is one the app may read, which is the point: the runtime lives
    /// on a removable volume and macOS does not reliably remember permission for those.
    public func chooseRuntimeFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose the folder that holds venv and models"
        panel.directoryURL = paths.runtimeRoot
        guard panel.runModal() == .OK, let url = panel.url else { return }
        useRuntime(at: url)
    }

    /// Switches to `root`, remembering it for the next launch and re-probing the engines.
    public func useRuntime(at root: URL) {
        do {
            try RuntimePaths.saveRoot(root)
        } catch {
            activity = .failed("cannot remember \(root.path): \(error)")
            return
        }
        let fresh = RuntimePaths(runtimeRoot: root)
        paths = fresh
        let runner = EngineRunner(paths: fresh)
        self.runner = runner
        builder = SongBuilder(runner: runner)
        arranger = Arranger(runner: runner, paths: fresh)
        splitter = StemSplitter(paths: fresh)
        assistant = PromptAssistant(paths: fresh)
        log.append("engine folder: \(fresh.location)")
    }
    public var promptModelReady: Bool { get async { await assistant.isAvailable } }
    public var stemsReady: Bool { get async { await splitter.isAvailable } }

    /// Runs an idea through the prompt helper and hands back what it wrote, for the try-it box
    /// on the settings page. Never touches the song.
    public func tryPrompt(_ idea: String) async -> String {
        do {
            let result = try await assistant.expand(idea: idea, lyrics: false)
            return result.title.isEmpty ? result.caption : "\(result.title) — \(result.caption)"
        } catch {
            return "\(error)"
        }
    }

    /// Why Generate is unavailable, in one line the button can show as its tooltip.
    public var generateBlocker: String? {
        guard let project else { return "Open or make a project first" }
        if let status = probedStatuses.first(where: { $0.backend == project.settings.backend }),
            !status.isAvailable
        {
            return "\(status.backend.label) needs \(status.missing.joined(separator: ", "))"
        }
        if project.settings.source == .text, project.prompt.isEmpty, project.title.isEmpty {
            return "Describe the song first"
        }
        if project.settings.source == .midi, project.score.tracks.isEmpty {
            return "Import a MIDI score first"
        }
        return nil
    }

    public func reload() {
        projects = store.list()
        purgeTrashIfDue()
        if let project { selection = project.id }
    }

    /// Songs leave the trash on their own once the 30 days are up.
    private func purgeTrashIfDue() {
        for project in LibraryQuery.expired(projects) {
            _ = try? store.delete(project)
        }
        if projects.contains(where: {
            $0.library.isTrashed && $0.library.purgeDate() ?? .distantFuture <= Date()
        }) {
            projects = store.list()
        }
    }

    public func open(_ id: UUID?) {
        selection = id
        project = projects.first { $0.id == id }
        selectedTrack = project?.score.tracks.first?.id
        selectedNote = nil
        asideScore = nil
        notesBase = project.map { NotesDrift.Text(lyrics: $0.lyrics, style: $0.prompt) }
        log = []
        activity = .idle
        player.pause()
        player.score = project?.score ?? Score()
        timelinePlayer.pause()
        if let project { _ = try? store.save(project) }
    }

    public func newProject() {
        let project = Project(title: "Untitled", prompt: "")
        _ = try? store.save(project)
        reload()
        open(project.id)
    }

    /// Starts a new song on the same brief as an old one: settings, words, form, tempo and key, but no
    /// takes and no notes, so a prompt worth hearing again does not have to be retyped.
    public func reuse(_ id: UUID) {
        guard let source = projects.first(where: { $0.id == id }) else { return }
        let fresh = Project.reusing(source)
        _ = try? store.save(fresh)
        reload()
        open(fresh.id)
        log.append("new song from \(source.title)")
    }

    public func delete(_ id: UUID) {
        guard let victim = projects.first(where: { $0.id == id }) else { return }
        _ = try? store.delete(victim)
        if selection == id {
            project = nil
            selection = nil
        }
        reload()
    }

    public func save() {
        guard let project else { return }
        _ = try? store.save(project)
        reload()
    }

    public func update(_ body: (inout Project) -> Void) {
        guard var project else { return }
        // Typing in a field is one edit, not one per keystroke.
        if Date().timeIntervalSince(lastEdit) > 0.6 {
            undoStack.append(project)
            if undoStack.count > 60 { undoStack.removeFirst() }
        }
        lastEdit = Date()
        redoStack.removeAll()
        let previousScore = self.project?.score
        body(&project)
        project.modifiedAt = Date()
        // Notes carry the words and the style they were made with (shortcut: any score edit re-bases them,
        // which can hide a drift the words already had; upgrade if that warning must survive a note edit).
        if project.score != previousScore {
            notesBase = NotesDrift.Text(lyrics: project.lyrics, style: project.prompt)
        }
        self.project = project
        if let index = projects.firstIndex(where: { $0.id == project.id }) {
            projects[index] = project
        }
        _ = try? store.save(project)
        if player.score != project.score { player.score = project.score }
        timelinePlayer.arrangement = project.arrangement
    }

    public func updateSettings(_ body: (inout GenerationSettings) -> Void) {
        update { body(&$0.settings) }
    }

    /// The words and the style the notes were made with, and the notes a drift set aside.
    public var notesBase: NotesDrift.Text?
    public var asideScore: Score?

    /// Whether the notes still belong to the words and the style beside them.
    public var notesChange: NotesDrift.Change {
        guard let project, let notesBase else { return .none }
        return NotesDrift.change(
            base: notesBase,
            now: NotesDrift.Text(lyrics: project.lyrics, style: project.prompt))
    }

    /// Says the notes fit the words as they are now, so the drift line goes away.
    public func keepNotes() {
        guard let project else { return }
        notesBase = NotesDrift.Text(lyrics: project.lyrics, style: project.prompt)
    }

    /// The words and the style both changed: the notes belong to another song, so they step aside.
    public func setNotesAside() {
        guard let project, project.score.noteCount > 0, notesChange == .aside else { return }
        asideScore = project.score
        update { $0.score = Score() }
        keepNotes()
        log.append("notes set aside: the words and the style both changed")
    }

    /// Puts the notes a drift set aside back where they were.
    public func bringNotesBack() {
        guard let score = asideScore else { return }
        update { $0.score = score }
        asideScore = nil
        log.append("notes brought back")
    }

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    public func undo() {
        guard let previous = undoStack.popLast(), let current = project else { return }
        redoStack.append(current)
        apply(previous)
        log.append("undo")
    }

    public func redo() {
        guard let next = redoStack.popLast(), let current = project else { return }
        undoStack.append(current)
        apply(next)
        log.append("redo")
    }

    /// Puts a snapshot back without recording it again.
    private func apply(_ project: Project) {
        self.project = project
        replace(project)
        _ = try? store.save(project)
        player.score = project.score
        timelinePlayer.arrangement = project.arrangement
    }

    // MARK: Library actions

    public func toggleFavourite(_ id: UUID) {
        guard var project = projects.first(where: { $0.id == id }) else { return }
        project.library.favourite.toggle()
        project.modifiedAt = Date()
        _ = try? store.save(project)
        replace(project)
    }

    public func trash(_ id: UUID) {
        guard var project = projects.first(where: { $0.id == id }) else { return }
        project.library.trashedAt = Date()
        _ = try? store.save(project)
        replace(project)
        if selection == id { open(nil) }
    }

    public func restore(_ id: UUID) {
        guard var project = projects.first(where: { $0.id == id }) else { return }
        project.library.trashedAt = nil
        _ = try? store.save(project)
        replace(project)
    }

    /// Empties the trash now, or one song out of it.
    public func emptyTrash(_ id: UUID? = nil) {
        let victims = projects.filter { project in
            project.library.isTrashed && (id == nil || project.id == id)
        }
        for victim in victims {
            _ = try? store.delete(victim)
            if selection == victim.id { open(nil) }
        }
        reload()
    }

    /// Bulk actions over the library selection: one pass, one save per song.
    public func bulkFavourite(_ favourite: Bool) {
        for id in selectedProjects {
            guard var project = projects.first(where: { $0.id == id }) else { continue }
            project.library.favourite = favourite
            _ = try? store.save(project)
            replace(project)
        }
    }

    public func bulkTag(_ name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        for id in selectedProjects { addTag(clean, to: id) }
    }

    public func bulkCollection(_ name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        for id in selectedProjects { addToCollection(clean, id: id) }
    }

    public func bulkTrash() {
        for id in selectedProjects { trash(id) }
        selectedProjects = []
    }

    /// Names every chosen song from its own words; the names it replaced stay here so one press
    /// puts them back.
    public var bulkTitleUndo: [UUID: String] = [:]

    public func bulkSuggestTitles() {
        let chosen = projects.filter { selectedProjects.contains($0.id) }
        let renames = TitleSuggester.renames(chosen)
        guard !renames.new.isEmpty else {
            log.append("titles: every chosen song already says its own name")
            return
        }
        for (id, title) in renames.new {
            guard var project = projects.first(where: { $0.id == id }) else { continue }
            project.title = title
            _ = try? store.save(project)
            replace(project)
        }
        bulkTitleUndo = renames.old
        log.append("titles: named \(renames.new.count)")
    }

    public func undoBulkTitles() {
        for (id, title) in bulkTitleUndo {
            guard var project = projects.first(where: { $0.id == id }) else { continue }
            project.title = title
            _ = try? store.save(project)
            replace(project)
        }
        bulkTitleUndo = [:]
    }

    public func addTag(_ name: String, to id: UUID) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, var project = projects.first(where: { $0.id == id }) else { return }
        if !project.library.tags.contains(clean) { project.library.tags.append(clean) }
        _ = try? store.save(project)
        replace(project)
    }

    public func removeTag(_ name: String, from id: UUID) {
        guard var project = projects.first(where: { $0.id == id }) else { return }
        project.library.tags.removeAll { $0 == name }
        _ = try? store.save(project)
        replace(project)
    }

    public func addToCollection(_ name: String, id: UUID) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, var project = projects.first(where: { $0.id == id }) else { return }
        if !project.library.collections.contains(clean) {
            project.library.collections.append(clean)
        }
        _ = try? store.save(project)
        replace(project)
    }

    public func removeFromCollection(_ name: String, id: UUID) {
        guard var project = projects.first(where: { $0.id == id }) else { return }
        project.library.collections.removeAll { $0 == name }
        _ = try? store.save(project)
        replace(project)
    }

    private func replace(_ project: Project) {
        if let index = projects.firstIndex(where: { $0.id == project.id }) {
            projects[index] = project
        }
        if self.project?.id == project.id { self.project = project }
    }

    // MARK: Transport

    /// Seconds per score tick, so the readouts match what is heard.
    public var secondsPerTick: Double {
        guard let project else { return 0 }
        return 60.0 / max(1, project.score.tempoBPM) / Double(max(1, project.score.ppq))
    }

    public func togglePlayback() {
        guard let project, !project.score.tracks.isEmpty else { return }
        player.score = project.score
        if !player.isPlaying { pausePlayback(except: .score) }
        player.toggle()
    }

    public func nudgePlayhead(byBeats beats: Int) {
        guard let project else { return }
        player.nudge(beats * project.score.ppq)
    }

    /// The DAW plays the arrangement, so what is heard is the mix that will be exported.
    public func toggleTimelinePlayback() {
        guard let project, !project.arrangement.isEmpty else { return }
        timelinePlayer.resolve = { [store] name in
            name.hasPrefix("/")
                ? URL(fileURLWithPath: name)
                : store.bundleURL(for: project.id).appending(path: name)
        }
        timelinePlayer.arrangement = project.arrangement
        if !timelinePlayer.isPlaying { pausePlayback(except: .timeline) }
        timelinePlayer.toggle()
    }

    // MARK: Generation

    /// Generates the song the settings describe: a caption from text, a picture or a recording,
    /// or the score itself; in as many pieces as asked, looped, and placed before or after the
    /// recording it came from. The work itself lives in `SongBuilder`, which the command-line
    /// tool drives too.
    public func generate() {
        guard let project, activity == .idle else { return }
        // A tempo written in the prompt is the tempo the song is played at, so the bars, the MIDI
        // export and the engine all agree on it.
        if let named = TempoText.bpm(in: project.prompt),
            named != Int(project.score.tempoBPM.rounded())
        {
            update { $0.score.tempoBPM = Double(named) }
            log.append("tempo: \(named) BPM from the prompt")
        }
        activity = .generating
        let bundle = store.bundleURL(for: project.id)
        // The engine commits each window to the session's audio, so the take can be heard while
        // it is made rather than after.
        if liveListen {
            livePlayer.onFirstFrames = { [weak self] in
                self?.log.append("live: the take is playing while it is written")
            }
            livePlayer.start(
                under: bundle.appending(path: "generation", directoryHint: .isDirectory))
            liveListening = true
        }

        let count = max(1, min(4, project.settings.takes))
        Task { [self] in
            do {
                var wroteNotes = false
                for index in 0..<count {
                    if count > 1 { log.append("take \(index + 1)/\(count)") }
                    let outcome = try await builder.build(project: project, bundle: bundle) {
                        [weak self] line in
                        Task { @MainActor in self?.log.append(line) }
                    }
                    adoptRenderedAudio(
                        at: outcome.audio,
                        session: outcome.sessionEvents?.deletingLastPathComponent())
                    if let events = outcome.sessionEvents, adoptPlannedScore(at: events) {
                        wroteNotes = true
                    }
                }
                // A run that finished answers whatever the last one complained about.
                if project.lastError != nil { update { $0.lastError = nil } }
                activity = .idle
                // A cover while the song is still fresh, the way remiqora draws one after a run.
                if autoCover { _ = drawCover(for: project.id) }
                // The notes are what the next edit works on, so they are written while the audio
                // is still fresh rather than waiting for a button press.
                if project.settings.transcribeAfter {
                    // A plan this run wrote is already the notes; only a run without one needs the
                    // audio read, or the previous take's notes would pass as this take's.
                    if wroteNotes {
                        log.append("MIDI: the engine wrote the notes, nothing to transcribe")
                    } else if muscriptorReady == true {
                        transcribe(automatic: true)
                    } else {
                        log.append("MIDI: skipped, muscriptor does not import from the venv")
                    }
                }
            } catch {
                let said = String(describing: error)
                // The reason stays with the song, so it is still there after a relaunch.
                update { $0.lastError = said }
                activity = .failed(said)
            }
            livePlayer.stop()
            liveListening = false
            // Whether it worked or not, the engine is free now.
            pumpQueue()
        }
    }

    /// The last failure, as a person can read it, for the song on screen.
    public var takeError: TakeError? {
        project?.lastError.map(TakeError.describe)
    }

    /// Hides the failure line without waiting for a run that works.
    public func forgetFailure() {
        guard project?.lastError != nil else { return }
        update { $0.lastError = nil }
    }

    /// Puts this song in line instead of starting it, for when another one is already running.
    public func enqueueGeneration() {
        guard let project else { return }
        queue.add(QueuedJob(projectID: project.id, title: project.title))
        queue.save()
        log.append("queued \(project.title) — \(queue.jobs.count) waiting")
    }

    /// Starts the next queued song when nothing else is running. Called after every finished job
    /// and when the app opens, so a queue left from last time picks up where it stopped.
    public func pumpQueue() {
        guard activity == .idle, let job = queue.next else { return }
        queue.remove(job.id)
        queue.save()
        open(job.projectID)
        // Opening a song changes what Generate would read, so the job runs against the song as
        // it stands now rather than a stale snapshot of its prompt.
        generate()
    }

    /// A finished render becomes the song's audio, a take of its own, and the first lane of its
    /// arrangement.
    private func adoptRenderedAudio(at url: URL, session: URL? = nil) {
        let seconds = (try? AudioAssembly.seconds(AudioAssembly.read(url))) ?? 0
        update { project in
            project.audioFile = "audio.wav"
            project.arrangement.lanes = [
                Lane(name: "Song", clips: [Clip(file: "audio.wav", length: seconds)])
            ]
            project.arrangement.playhead = 0
        }
        // Every render keeps its own copy, so two takes can be compared and one kept.
        let bundle = store.bundleURL(for: project?.id ?? UUID())
        let name = "take-\(UUID().uuidString.prefix(8)).wav"
        let destination = bundle.appending(path: name)
        // The session stays with the take: a retake redoes it from the score it wrote.
        var relative: String?
        if let session {
            let root = bundle.standardizedFileURL.path
            let path = session.standardizedFileURL.path
            if path.hasPrefix(root + "/") { relative = String(path.dropFirst(root.count + 1)) }
        }
        if (try? FileManager.default.copyItem(at: url, to: destination)) != nil {
            update { project in
                project.takes.append(
                    Take(
                        file: name,
                        prompt: project.prompt,
                        lyrics: project.lyrics,
                        seed: project.seed,
                        seconds: seconds,
                        session: relative))
            }
        }
        timelinePlayer.arrangement = project?.arrangement ?? Arrangement()
    }

    /// Redoes the take from bar `bar` on: the engine keeps the opening of the take's own score and
    /// writes the rest again, and the result arrives as a new take to compare.
    public func retakeFrom(bar: Int) {
        guard let project else { return }
        guard activity == .idle else {
            // The button stays usable while a run is in flight (the MIDI read after a generation is
            // part of that run), so a press then says why it waited instead of doing nothing.
            log.append("retake: wait for the run in progress to finish")
            return
        }
        guard let take = project.takes.first(where: \.starred) ?? project.takes.last else {
            log.append("retake: there is no take to redo")
            return
        }
        guard let name = take.session else {
            log.append("retake: this take has no engine session to redo")
            return
        }
        let bundle = store.bundleURL(for: project.id)
        let session = bundle.appending(path: name)
        guard let abc = AbcScore.abcText(inSessionAt: session.appending(path: "events.jsonl"))
        else {
            log.append("retake: the take's session has no score")
            return
        }
        // A bar line where every voice has finished is not every bar, so the nearest one at or
        // before the asked bar is used: pressing the button must never do nothing at all.
        guard let cut = AbcRetake.nearestCut(abc, keep: max(1, bar - 1)) else {
            log.append("retake: the take's score has no bar boundary to keep")
            return
        }
        if cut.bars != max(1, bar - 1) {
            log.append(
                "retake: bar \(bar) is no place every voice has finished; keeping \(cut.bars) bars")
        }
        let settings = project.settings
        activity = .generating
        beginStep("Redoing from bar \(cut.bars + 1)")
        log.append("retake: keeping \(cut.bars) bars, writing the rest again")
        let seed = project.seed.map { $0 &+ 1 }
        Task { [self] in
            do {
                let produced = try await runner.retake(
                    session: session,
                    prefix: cut.prefix,
                    destination: bundle,
                    seed: seed,
                    bits: settings.quality.bits,
                    steps: settings.steps,
                    cfgScale: settings.cfgScale
                ) { [weak self] line in
                    Task { @MainActor in self?.noteStep(line) }
                }
                endStep()
                adoptRenderedAudio(
                    at: produced, session: produced.deletingLastPathComponent())
                // The redo wrote its own plan for the part it rewrote: without this the notes and
                // score.mid would still describe the take that was just replaced.
                if adoptPlannedScore(
                    at: produced.deletingLastPathComponent().appending(path: "events.jsonl"))
                {
                    log.append("retake: the notes follow the new take")
                }
                log.append("retake: a new take from bar \(cut.bars + 1)")
                update { $0.lastError = nil }
                activity = .idle
            } catch {
                endStep()
                let said = String(describing: error)
                update { $0.lastError = said }
                activity = .failed(said)
            }
            pumpQueue()
        }
    }

    /// Marks a take as the one to keep, clearing the star on the others.
    public func starTake(_ id: UUID) {
        update { project in
            for index in project.takes.indices {
                project.takes[index].starred = project.takes[index].id == id
            }
        }
    }

    /// Keeps the starred take and moves the rest to the trash, the way a take comparison ends.
    public func keepStarredTake() {
        guard let project, let best = project.takes.first(where: \.starred) else { return }
        selectTake(best.id)
        update { project in
            let doomed = project.takes.filter { $0.id != best.id }
            project.takes.removeAll { $0.id != best.id }
            let bundle = self.store.bundleURL(for: project.id)
            for take in doomed {
                try? FileManager.default.removeItem(at: bundle.appending(path: take.file))
            }
        }
    }

    /// Listens to a different take: the song's audio and first lane follow the choice.
    public func selectTake(_ id: UUID) {
        guard let project, let take = project.takes.first(where: { $0.id == id }) else { return }
        let bundle = store.bundleURL(for: project.id)
        guard FileManager.default.fileExists(atPath: bundle.appending(path: take.file).path) else {
            activity = .failed("take is missing from the bundle: \(take.file)")
            return
        }
        update { project in
            project.audioFile = take.file
            project.arrangement.lanes = [
                Lane(name: "Song", clips: [Clip(file: take.file, length: take.seconds)])
            ]
        }
        timelinePlayer.arrangement = project.arrangement
        log.append("take: \(take.file)")
    }

    /// Flips between the two newest takes, so the same stretch can be heard both ways at once.
    public func swapTake() {
        guard let project, project.takes.count > 1 else { return }
        let other =
            project.takes.last(where: { $0.file != project.audioFile }) ?? project.takes[0]
        selectTake(other.id)
    }

    /// Removes a take from the list and the disk, keeping the audio it is not playing.
    public func deleteTake(_ id: UUID) {
        guard let project, let take = project.takes.first(where: { $0.id == id }) else { return }
        guard project.audioFile != take.file else {
            activity = .failed("this take is the one playing; pick another first")
            return
        }
        let bundle = store.bundleURL(for: project.id)
        try? FileManager.default.removeItem(at: bundle.appending(path: take.file))
        update { $0.takes.removeAll { $0.id == id } }
        log.append("deleted take: \(take.file)")
    }

    /// Keeps the first `seconds` of the current audio and writes the rest again, so a take that
    /// goes wrong after the intro is not thrown away.
    public func regenerate(from seconds: Double) {
        guard var project, activity == .idle else { return }
        let bundle = store.bundleURL(for: project.id)
        guard let audioName = project.audioFile,
            let kept = try? AudioAssembly.read(bundle.appending(path: audioName))
        else {
            activity = .failed("there is no audio to keep")
            return
        }
        let total = AudioAssembly.seconds(kept)
        guard seconds > 0.5, seconds < total - 0.5 else {
            activity = .failed(
                String(format: "the cut must fall inside the take (0.5–%.1f s)", total - 0.5))
            return
        }
        activity = .generating
        log = []
        // The kept head is cut to the exact frame, so the join lands on the sample the user chose.
        guard let keptPart = SampleMaker.slice(kept, from: 0, seconds: seconds) else {
            activity = .failed("cannot cut the kept part")
            return
        }
        // The rest is written with the same prompt and settings, from the cut onwards.
        project.settings.seconds = max(2, total - seconds)
        Task { [self] in
            do {
                let outcome = try await builder.build(project: project, bundle: bundle) {
                    [weak self] line in
                    Task { @MainActor in self?.log.append(line) }
                }
                let tail = try AudioAssembly.read(outcome.audio)
                let joined = try AudioAssembly.concat([keptPart, tail], crossfade: 0)
                try AudioAssembly.write(joined, to: outcome.audio)
                adoptRenderedAudio(at: outcome.audio)
                log.append(
                    String(
                        format: "kept %.1f s, wrote %.1f s", seconds, AudioAssembly.seconds(joined))
                )
                activity = .idle
            } catch {
                activity = .failed(String(describing: error))
            }
        }
    }

    /// ACE plans an ABC score before it sings; that score is the editable MIDI of the song.
    /// Returns whether this run wrote one, so a run that did not is not mistaken for one that did
    /// and the previous take's notes are not left standing as if they described the new audio.
    @discardableResult
    private func adoptPlannedScore(at events: URL) -> Bool {
        guard let score = (try? AbcScore.score(inSessionAt: events)) ?? nil else {
            log.append("no planned score in \(events.lastPathComponent)")
            return false
        }
        update {
            $0.score = score
            $0.transcribed = true
        }
        if let project {
            _ = try? store.writeMIDI(project)
        }
        selectedTrack = score.tracks.first?.id
        log.append("score: \(score.tracks.count) tracks, \(score.noteCount) notes")
        return true
    }

    /// Reads the notes out of the audio.
    ///
    /// `automatic` marks the run that follows a finished generation: there the audio is already
    /// delivered, so a transcription that cannot start is reported in the log instead of
    /// replacing the song's state with an error.
    public func transcribe(automatic: Bool = false) {
        guard let project, activity == .idle, let audio = store.audioURL(for: project) else {
            return
        }
        activity = .transcribing
        beginStep("Reading the audio")
        let output = store.midiURL(for: project)
        Task { [self] in
            do {
                try await runner.transcribe(audio: audio, output: output) { [weak self] line in
                    Task { @MainActor in self?.noteStep(line) }
                }
                endStep()
                let score = try self.store.loadMIDI(output)
                self.update {
                    $0.score = score
                    $0.transcribed = true
                    $0.notesFrom = .take(n: $0.takes.isEmpty ? nil : $0.takes.count)
                }
                self.selectedTrack = score.tracks.first?.id
                self.activity = .idle
                self.log.append("MIDI: \(score.tracks.count) tracks, \(score.noteCount) notes")
            } catch {
                endStep()
                self.activity = .idle
                let reason = String(describing: error)
                if automatic {
                    self.log.append("MIDI: not written — \(reason)")
                } else {
                    self.activity = .failed(reason)
                }
            }
        }
    }

    /// Starts a step whose progress the toolbar shows: the detail line plus, when the engine
    /// prints one, a real fraction.
    private func beginStep(_ detail: String) {
        stepDetail = detail
        stepFraction = nil
        stepStarted = Date()
    }

    /// Takes the engine's own line as the step's detail, and a percentage out of it if it has one.
    private func noteStep(_ line: String) {
        log.append(line)
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        if let percent = Self.percent(in: trimmed) {
            stepFraction = percent
            if let stage = stepDetail, let range = trimmed.range(of: "%") {
                stepDetail =
                    "\(stage.components(separatedBy: " · ").first ?? stage) · \(trimmed[..<range.upperBound])"
            }
        } else if !trimmed.hasPrefix("{") {
            // muscriptor reports stages rather than percentages; the newest stage is the detail.
            stepDetail = trimmed.count > 60 ? String(trimmed.prefix(60)) + "…" : trimmed
        }
    }

    private func endStep() {
        stepDetail = nil
        stepFraction = nil
        stepStarted = nil
    }

    /// Seconds the current step has been running, for the toolbar's clock.
    public var stepSeconds: Int { stepStarted.map { Int(Date().timeIntervalSince($0)) } ?? 0 }

    /// The first percentage in a line, as a fraction, so "42%" becomes 0.42.
    static func percent(in line: String) -> Double? {
        guard let range = line.range(of: #"(\d{1,3})\s*%"#, options: .regularExpression) else {
            return nil
        }
        let digits = line[range].prefix { $0.isNumber }
        guard let value = Double(digits), value <= 100 else { return nil }
        return value / 100
    }

    // MARK: Arranger

    /// Adds a generated part as its own lane, extends the take, or covers the notes.
    public func arrange(prompt: String) {
        guard let project, activity == .idle else { return }
        activity = .arranging
        log = []
        let bundle = store.bundleURL(for: project.id)
        let request = Arranger.Request(
            task: arrangerTask,
            part: arrangerTask == .addPart ? arrangerPart : nil,
            prompt: prompt.isEmpty ? project.prompt : prompt,
            seconds: arrangerSeconds,
            start: arrangerTask == .extend
                ? project.arrangement.duration : project.arrangement.playhead,
            seed: project.seed,
            bits: project.settings.quality.bits,
            steps: project.settings.steps,
            cfgScale: project.settings.cfgScale
        )
        let score = project.score
        let backend = project.settings.backend
        Task { [self] in
            do {
                let count = max(1, min(4, arrangerVariants))
                for index in 0..<count {
                    let result = try await arranger.run(
                        request, bundle: bundle, score: score, backend: backend
                    ) { [weak self] line in
                        Task { @MainActor in self?.log.append(line) }
                    }
                    var lane = result.lane
                    lane.name = Arranger.variantName(
                        result.lane.name, index: index, of: count
                    )
                    update { $0.arrangement.lanes.append(lane) }
                    timelinePlayer.arrangement = self.project?.arrangement ?? Arrangement()
                }
                activity = .idle
            } catch {
                activity = .failed(String(describing: error))
            }
        }
    }

    /// Makes a sound rather than a part: a hit, a loop cut to bars, or a texture.
    /// `variants` is how many are made in a row, each on its own lane, so the best one is kept.
    public func makeSample(kind: SampleMaker.Kind, description text: String) {
        guard let project, activity == .idle else { return }
        activity = .arranging
        log = []
        let bundle = store.bundleURL(for: project.id)
        let bpm = project.score.tempoBPM
        let bars = max(1, sampleBars)
        let seconds =
            kind == .loop
            ? SampleMaker.seconds(kind: kind, bpm: bpm, bars: bars)
            : max(0.5, min(30, sampleSeconds))
        let caption =
            text.isEmpty
            ? kind.captionPrefix : "\(kind.captionPrefix), \(text)"
        let backend = project.settings.backend
        let seed = project.seed
        let start = project.arrangement.playhead
        let count = max(1, min(4, sampleVariants))
        Task { [self] in
            do {
                for variant in 1...count {
                    let produced = try await runner.generate(
                        caption: caption,
                        lyrics: "",
                        duration: seconds,
                        seed: seed,
                        destination: bundle,
                        score: nil,
                        wholeSong: false,
                        backend: backend
                    ) { [weak self] line in
                        Task { @MainActor in self?.log.append(line) }
                    }
                    let raw = try AudioAssembly.read(produced)
                    let shaped = SampleMaker.prepare(raw, kind: kind, bpm: bpm, bars: bars)
                    let name = "sample-\(UUID().uuidString.prefix(8)).wav"
                    let destination = bundle.appending(path: name)
                    try? FileManager.default.removeItem(at: produced)
                    try AudioAssembly.write(shaped, to: destination)
                    let length = AudioAssembly.seconds(shaped)
                    let base = text.isEmpty ? kind.label : text
                    let lane = Lane(
                        name: count > 1 ? "\(base) \(variant)" : base,
                        clips: [Clip(file: name, start: start, length: length)],
                        hue: kind == .oneShot ? 0.08 : 0.62)
                    update { $0.arrangement.lanes.append(lane) }
                    timelinePlayer.arrangement = self.project?.arrangement ?? Arrangement()
                    log.append(String(format: "%@: %.2f s", lane.name, length))
                }
                activity = .idle
            } catch {
                activity = .failed(String(describing: error))
            }
        }
    }

    // MARK: Arrangement editing
    public func mutateArrangement(_ body: (inout Arrangement) -> Void) {
        update { body(&$0.arrangement) }
        timelinePlayer.arrangement = project?.arrangement ?? Arrangement()
    }

    public func addLane(name: String) {
        mutateArrangement { $0.lanes.append(Lane(name: name)) }
    }

    public func removeLane(_ id: UUID) {
        mutateArrangement { $0.lanes.removeAll { $0.id == id } }
    }

    /// Puts a file on a lane at the playhead, importing it into the bundle when it is outside.
    public func addClip(_ url: URL, to laneID: UUID) {
        guard let project else { return }
        let bundle = store.bundleURL(for: project.id)
        var name = url.lastPathComponent
        if !url.path.hasPrefix(bundle.path) {
            try? FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
            let destination = bundle.appending(path: name)
            if FileManager.default.fileExists(atPath: destination.path) {
                name = "\(UUID().uuidString.prefix(6))-\(name)"
            }
            try? FileManager.default.copyItem(at: url, to: bundle.appending(path: name))
        }
        let seconds =
            (try? AudioAssembly.seconds(
                AudioAssembly.read(
                    bundle.appending(path: name)))) ?? 0
        mutateArrangement { arrangement in
            guard let index = arrangement.lanes.firstIndex(where: { $0.id == laneID }) else {
                return
            }
            arrangement.lanes[index].clips.append(
                Clip(file: name, start: arrangement.playhead, length: seconds))
        }
    }

    public func removeClip(_ clipID: UUID, from laneID: UUID) {
        guard
            let clip = project?.arrangement.lanes.first(where: { $0.id == laneID })?.clips
                .first(where: { $0.id == clipID })
        else { return }
        clipTrash.take(clip, from: laneID)
        mutateArrangement { arrangement in
            guard let index = arrangement.lanes.firstIndex(where: { $0.id == laneID }) else {
                return
            }
            arrangement.lanes[index].clips.removeAll { $0.id == clipID }
        }
    }

    /// Removes the loop region's span from every lane and closes the gap, so the arrangement is
    /// shorter by that much and everything after it moves left.
    public func eraseSelectedRange() {
        let start = project?.arrangement.loopStart ?? 0
        let end = project?.arrangement.loopEnd ?? 0
        guard end > start + 0.01 else { return }
        mutateArrangement { arrangement in
            arrangement.erasing(start...end)
            arrangement.loopStart = 0
            arrangement.loopEnd = 0
            arrangement.playhead = min(arrangement.playhead, arrangement.duration)
        }
        timelinePlayer.loopRange = 0...0.01
        log.append(String(format: "erased %.2f s from every lane", end - start))
    }

    /// Puts the clips removed since the last restore back where they were.
    public func restoreTrashedClips() {
        guard !clipTrash.isEmpty else { return }
        mutateArrangement { arrangement in clipTrash.restore(into: &arrangement) }
    }

    public func updateLane(_ id: UUID, _ body: (inout Lane) -> Void) {
        mutateArrangement { arrangement in
            guard let index = arrangement.lanes.firstIndex(where: { $0.id == id }) else { return }
            body(&arrangement.lanes[index])
        }
    }

    public func updateClip(_ id: UUID, in laneID: UUID, _ body: (inout Clip) -> Void) {
        mutateArrangement { arrangement in
            guard let laneIndex = arrangement.lanes.firstIndex(where: { $0.id == laneID }),
                let clipIndex = arrangement.lanes[laneIndex].clips.firstIndex(where: { $0.id == id }
                )
            else { return }
            body(&arrangement.lanes[laneIndex].clips[clipIndex])
        }
    }

    /// Cuts a clip in two at `at`, keeping both halves pointing at the same source so the cut
    /// is non-destructive: the file is untouched, only the offsets and lengths change.
    public func splitClip(_ clipID: UUID, in laneID: UUID, at time: Double) {
        mutateArrangement { arrangement in
            guard let laneIndex = arrangement.lanes.firstIndex(where: { $0.id == laneID }),
                let clipIndex = arrangement.lanes[laneIndex].clips.firstIndex(where: {
                    $0.id == clipID
                })
            else { return }
            var left = arrangement.lanes[laneIndex].clips[clipIndex]
            let end = left.start + (left.length ?? 0)
            guard time > left.start + 0.01, time < end - 0.01 else { return }
            let cut = time - left.start
            var right = left
            right.id = UUID()
            left.length = cut
            left.fadeOut = min(left.fadeOut, cut / 2)
            right.start = time
            right.offset = left.offset + cut
            right.length = (left.length.map { _ in end - time })
            right.fadeIn = min(right.fadeIn, (right.length ?? 0) / 2)
            arrangement.lanes[laneIndex].clips[clipIndex] = left
            arrangement.lanes[laneIndex].clips.insert(right, at: clipIndex + 1)
        }
    }

    /// The clip the keyboard acts on, as a lane and clip pair.
    private var selectedClipPair: (clip: UUID, lane: UUID)? {
        guard let clip = selectedClipID, let lane = selectedLaneID else { return nil }
        return (clip, lane)
    }

    /// Cuts the selected clip at the playhead, the way the clip's own button does.
    public func splitSelectedClip() {
        guard let pair = selectedClipPair else { return }
        splitClip(pair.clip, in: pair.lane, at: timelinePlayer.position)
    }

    public func duplicateSelectedClip() {
        guard let pair = selectedClipPair else { return }
        duplicateClip(pair.clip, in: pair.lane)
    }

    public func deleteSelectedClip() {
        guard let pair = selectedClipPair else { return }
        removeClip(pair.clip, from: pair.lane)
        selectedClipID = nil
    }

    /// Mutes or unmutes the lane the keyboard is on.
    public func toggleSelectedLaneMute() {
        // With nothing selected the key still does the obvious thing on a one-lane song,
        // instead of quietly doing nothing.
        let lane = selectedLaneID ?? project?.arrangement.lanes.first?.id
        guard let lane else { return }
        mutateArrangement { arrangement in
            guard let index = arrangement.lanes.firstIndex(where: { $0.id == lane }) else { return }
            arrangement.lanes[index].muted.toggle()
        }
    }

    /// A copy of the clip, placed straight after it, selected-ready.
    public func duplicateClip(_ clipID: UUID, in laneID: UUID) {
        mutateArrangement { arrangement in
            guard let laneIndex = arrangement.lanes.firstIndex(where: { $0.id == laneID }),
                let clip = arrangement.lanes[laneIndex].clips.first(where: { $0.id == clipID })
            else { return }
            var copy = clip
            copy.id = UUID()
            copy.start = clip.start + (clip.length ?? 0)
            arrangement.lanes[laneIndex].clips.append(copy)
        }
    }

    // MARK: LoRA sets

    /// Adds recordings to the open set, making it first if there is not one yet.
    ///
    /// The files are copied into the set's folder so the set survives the originals moving.
    public func addLoraAudio(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        var dataset =
            loraDatasets.first(where: { $0.name == loraName })
            ?? LoraDataset(
                name: loraName.isEmpty ? "Set \(loraDatasets.count + 1)" : loraName,
                trigger: loraTrigger)
        if loraName.isEmpty { loraName = dataset.name }
        do {
            for url in urls {
                let name = try loraStore.add(url, to: dataset)
                dataset.files.append(name)
            }
            try loraStore.save(dataset)
            loraDatasets = loraStore.list()
            log.append("LoRA set \(dataset.name): \(dataset.files.count) recordings")
        } catch {
            activity = .failed("Could not add to the LoRA set: \(error)")
        }
    }

    public func saveLoraDataset() {
        let name = loraName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else {
            log.append("Give the LoRA set a name first")
            return
        }
        var dataset =
            loraDatasets.first(where: { $0.name == name })
            ?? LoraDataset(name: name, trigger: loraTrigger)
        dataset.trigger = loraTrigger
        do {
            try loraStore.save(dataset)
            loraDatasets = loraStore.list()
            log.append("LoRA set saved: \(name), \(dataset.files.count) recordings")
        } catch {
            activity = .failed("Could not save the LoRA set: \(error)")
        }
    }

    public func deleteLoraDataset(_ dataset: LoraDataset) {
        do {
            try loraStore.delete(dataset)
            loraDatasets = loraStore.list()
            log.append("LoRA set removed: \(dataset.name)")
        } catch {
            activity = .failed("Could not remove the LoRA set: \(error)")
        }
    }

    /// What training still needs. ACE-Step owns the trainer, so nothing starts without it.
    public var loraBlocker: String? {
        let missing = paths.status(of: .aceStep).missing
        guard missing.isEmpty else {
            return
                "Training runs in ACE-Step, which is not installed (\(missing.joined(separator: ", ")))."
        }
        guard loraDatasets.contains(where: { !$0.files.isEmpty }) else {
            return "Add a few recordings to a set first."
        }
        return nil
    }

    public func trainLora() {
        guard let blocker = loraBlocker else {
            log.append("ACE-Step's trainer is installed; start training from its own command line.")
            return
        }
        log.append("LoRA training not started: \(blocker)")
    }

    // MARK: Presets, memory and delivery

    /// Saves the current song's settings under a name the form can call back.
    public func savePreset(_ name: String) {
        guard let project else { return }
        presets.put(name: name, settings: project.settings)
        presets.save()
        log.append("preset saved: \(name)")
    }

    public func applyPreset(_ preset: GenerationPreset) {
        updateSettings { $0 = preset.settings }
        log.append("preset applied: \(preset.name)")
    }

    public func deletePreset(_ id: UUID) {
        presets.remove(id)
        presets.save()
    }

    /// Re-reads the machine's memory, for the header that shows what is left for a model.
    public func refreshStatus() {
        status = SystemStatus.read()
    }

    /// Frees the engine: the running generation is stopped and its model goes with it.
    public func unloadEngine() {
        guard activity != .idle else {
            log.append("nothing is loaded")
            return
        }
        cancel()
        log.append("engine unloaded")
        refreshStatus()
    }

    /// Writes every lane rendered on its own, beside a REAPER project, zipped for hand-off. Each
    /// stem starts at 0:00 and is as long as the song with the lane's level, pan and channel strip
    /// already applied, so a mix finished elsewhere sounds like this app (a neutral master, since
    /// the master is the DAW's job now).
    public func exportStemsZip(to url: URL) {
        guard let project else { return }
        let bundle = store.bundleURL(for: project.id)
        let staging = bundle.appending(path: "stems-zip", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: staging)
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            let seconds = project.arrangement.duration
            let audible = project.arrangement.lanes.filter(project.arrangement.isAudible)
            var handOff = Arrangement()
            for (index, lane) in audible.enumerated() {
                guard
                    let stem = try? Mixdown.renderLane(
                        lane, duration: seconds,
                        resolve: { name in
                            name.hasPrefix("/")
                                ? URL(fileURLWithPath: name) : bundle.appending(path: name)
                        })
                else { continue }
                // "01 Song.wav": numbered so the DAW keeps the lane order it was mixed in.
                let name =
                    String(format: "%02d ", index + 1)
                    + lane.name.replacingOccurrences(of: "/", with: "-")
                let file = name + ".wav"
                try AudioAssembly.write(stem, to: staging.appending(path: file))
                // One item per lane at 0:00 with nothing left to apply, since the stem carries it all.
                handOff.lanes.append(
                    Lane(
                        name: lane.name, clips: [Clip(file: file, start: 0, length: seconds)],
                        muted: false, solo: false, volume: 1, pan: 0, effects: ChannelEffects()))
            }
            guard !handOff.lanes.isEmpty else {
                log.append("export failed: no lane could be rendered")
                return
            }
            let text = ReaperProject.text(
                handOff, projectName: project.title, tempo: project.score.tempoBPM
            ) { name in staging.appending(path: URL(filePath: name).lastPathComponent) }
            try text.write(
                to: staging.appending(path: "\(project.title).rpp"), atomically: true,
                encoding: .utf8)
            let zip = bundle.appending(path: "\(project.id).zip")
            try? FileManager.default.removeItem(at: zip)
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/ditto")
            process.arguments = ["-c", "-k", "--norsrc", staging.path, zip.path]
            try process.run()
            process.waitUntilExit()
            try? FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: zip, to: url)
            log.append("exported \(url.lastPathComponent)")
        } catch {
            log.append("export failed: \(error)")
        }
    }

    // MARK: Export and stems

    /// Renders the arrangement and writes it in the chosen format with the song's tags.
    public func exportMix(to url: URL) {
        guard let project else { return }
        let bundle = store.bundleURL(for: project.id)
        let format = exportFormat
        let tags = AudioExport.Tags(
            title: project.title,
            artist: artistName,
            album: project.library.collections.first ?? "",
            comment: project.prompt
        )
        let cover = project.coverFile.map { bundle.appending(path: $0) }
        Task { [self] in
            do {
                let mix = try Mixdown.render(project.arrangement) { name in
                    name.hasPrefix("/") ? URL(fileURLWithPath: name) : bundle.appending(path: name)
                }
                try AudioExport.write(mix, to: url, format: format, tags: tags, cover: cover)
                log.append("exported \(url.lastPathComponent) (\(format.label))")
            } catch {
                activity = .failed("export failed: \(error)")
            }
        }
    }

    /// Writes any song out straight from the library, in the format the menu remembered.
    /// The file lands in the song's own `exports` folder, so nothing is overwritten by accident.
    public func download(_ id: UUID, as format: ExportFormat) {
        exportFormat = format
        guard let song = projects.first(where: { $0.id == id }) else { return }
        let bundle = store.bundleURL(for: song.id)
        let tags = AudioExport.Tags(
            title: song.title,
            artist: artistName,
            album: song.library.collections.first ?? "",
            comment: song.prompt
        )
        let cover = song.coverFile.map { bundle.appending(path: $0) }
        let folder = bundle.appending(path: "exports", directoryHint: .isDirectory)
        let stem = song.title.replacingOccurrences(of: "/", with: "-").trimmingCharacters(
            in: .whitespaces)
        let url = folder.appending(path: "\(stem.isEmpty ? "song" : stem).\(format.fileExtension)")
        Task { [self] in
            do {
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: true)
                // The mix first; a song whose lanes are all muted still downloads as it was generated.
                let rendered = try? Mixdown.render(song.arrangement) { name in
                    name.hasPrefix("/") ? URL(fileURLWithPath: name) : bundle.appending(path: name)
                }
                let buffer: AVAudioPCMBuffer
                if let rendered {
                    buffer = rendered
                } else if let audio = song.audioFile {
                    buffer = try AudioAssembly.read(bundle.appending(path: audio))
                } else {
                    throw AudioExport.Failure.cannotWrite("nothing to render")
                }
                try AudioExport.write(buffer, to: url, format: format, tags: tags, cover: cover)
                log.append("downloaded \(url.path)")
            } catch {
                activity = .failed("download failed: \(error)")
            }
        }
    }

    /// The stems already split for this song, so the panel can offer them without a rerun.
    public var stemsOnDisk: [StemSplitter.Stem: URL] {
        guard let project else { return [:] }
        let folder = store.bundleURL(for: project.id)
            .appending(path: "stems", directoryHint: .isDirectory)
        return StemSplitter.stems(in: folder)
    }

    /// Plays one stem on its own, so it can be judged before it is used or exported.
    public func audition(_ stem: StemSplitter.Stem) {
        guard let url = stemsOnDisk[stem] else { return }
        auditionPlayer?.stop()
        guard let player = try? AVAudioPlayer(contentsOf: url) else {
            log.append("could not open \(url.lastPathComponent)")
            return
        }
        auditionPlayer = player
        player.play()
        log.append("hearing \(stem.label)")
    }

    public func stopAudition() {
        auditionPlayer?.stop()
        auditionPlayer = nil
    }

    /// Writes one stem out on its own, in the format the file picker asked for.
    public func exportStem(_ stem: StemSplitter.Stem, to url: URL) {
        guard let source = stemsOnDisk[stem] else { return }
        do {
            if url.pathExtension.lowercased() == "wav" {
                try? FileManager.default.removeItem(at: url)
                try FileManager.default.copyItem(at: source, to: url)
            } else {
                let format = ExportFormat(rawValue: url.pathExtension.lowercased()) ?? .wav
                try AudioExport.write(
                    AudioAssembly.read(source), to: url, format: format,
                    tags: AudioExport.Tags(title: project?.title ?? stem.label))
            }
            log.append("\(stem.label) written to \(url.lastPathComponent)")
        } catch {
            activity = .failed("stem export: \(error)")
        }
    }

    /// Throws the split away, so the song can be split again with a newer model.
    public func deleteStems() {
        guard let project else { return }
        let folder = store.bundleURL(for: project.id)
            .appending(path: "stems", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: folder)
        update { project in
            let names = Set(StemSplitter.Stem.allCases.map(\.label))
            project.arrangement.lanes.removeAll { names.contains($0.name) }
        }
        timelinePlayer.invalidate()
        log.append("stems removed")
    }

    public func cancelStems() {
        Task { [splitter] in await splitter.cancel() }
    }

    /// Splits the song into stems and drops each one on its own lane.
    public func separateStems() {
        guard let project, activity == .idle, let audio = store.audioURL(for: project) else {
            return
        }
        activity = .separating
        let bundle = store.bundleURL(for: project.id)
        let destination = bundle.appending(path: "stems", directoryHint: .isDirectory)
        Task { [self] in
            do {
                let stems = try await splitter.split(audio: audio, destination: destination) {
                    [weak self] line in
                    Task { @MainActor in self?.log.append(line) }
                }
                update { project in
                    for (stem, url) in stems.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                        guard
                            let relative = url.path.split(separator: "/").suffix(2)
                                .joined(separator: "/") as String?
                        else { continue }
                        let seconds =
                            (try? AudioAssembly.seconds(AudioAssembly.read(url))) ?? 0
                        project.arrangement.lanes.append(
                            Lane(
                                name: stem.label,
                                clips: [Clip(file: relative, length: seconds)],
                                hue: stem == .vocals ? 0.9 : (stem == .drums ? 0.08 : 0.45)
                            ))
                    }
                }
                timelinePlayer.arrangement = self.project?.arrangement ?? Arrangement()
                activity = .idle
            } catch {
                activity = .failed("stems: \(error)")
            }
        }
    }

    /// Rewrites the prompt and title from a short phrase with the local language model.
    public func writePrompt(from idea: String) {
        guard activity == .idle else { return }
        activity = .writing
        Task { [self] in
            do {
                let result = try await assistant.expand(
                    idea: idea.isEmpty ? (project?.title ?? "") : idea,
                    lyrics: !(project?.lyrics.isEmpty ?? true)
                )
                update {
                    $0.prompt = result.caption
                    if !result.title.isEmpty, $0.title == "Untitled" { $0.title = result.title }
                }
                activity = .idle
                log.append("prompt written")
            } catch {
                activity = .failed("prompt: \(error)")
            }
        }
    }

    /// Writes the words for the song, one block per section, so the lyric row and the 歌詞で見る
    /// view have something to put under the notes.
    public func writeLyrics(from idea: String) {
        guard activity == .idle, let project else { return }
        activity = .writing
        Task { [self] in
            do {
                let text = try await assistant.writeLyrics(
                    idea: idea.isEmpty ? project.prompt : idea,
                    sections: project.sections.map(\.name)
                )
                update { $0.lyrics = text }
                activity = .idle
                log.append("lyrics written")
            } catch {
                activity = .failed("lyrics: \(error)")
            }
        }
    }

    /// Sets the whole song up from one phrase: name, caption, form and words in one model pass, so
    /// a new song is not three separate button presses.
    public func composeFromIdea(_ idea: String) {
        guard activity == .idle, let project else { return }
        activity = .writing
        Task { [self] in
            do {
                let made = try await assistant.compose(
                    idea: idea.isEmpty ? project.prompt : idea)
                let keepSections = !project.sections.isEmpty
                update {
                    if !made.title.isEmpty { $0.title = made.title }
                    if !made.caption.isEmpty { $0.prompt = made.caption }
                    if !made.lyrics.isEmpty { $0.lyrics = made.lyrics }
                    // A form already written by hand is kept: the words were asked for with its
                    // section names, so replacing it would throw the user's own form away.
                    if !keepSections, !made.sections.isEmpty {
                        $0.sections = made.sections.enumerated().map { index, name in
                            SongSection(name: name, startBar: index * 8 + 1, bars: 8)
                        }
                    }
                }
                activity = .idle
                log.append(
                    "idea composed: \(made.title.isEmpty ? "no title" : made.title) · "
                        + "\(made.sections.count) sections · \(made.lyrics.count) characters of words"
                )
            } catch {
                activity = .failed("idea: \(error)")
            }
        }
    }

    /// Names the song from its own words, so an untitled track gets a name that matches it.
    public func suggestTitle() {
        guard let project else { return }
        let title = TitleSuggester.suggest(
            lyrics: project.lyrics, prompt: project.prompt, fallback: project.title)
        guard title != project.title else { return }
        update { $0.title = title }
        log.append("title: \(title)")
    }

    public func cancel() {
        Task {
            await builder.cancel()
            await arranger.cancel()
            await splitter.cancel()
            await assistant.cancel()
            self.livePlayer.stop()
            self.liveListening = false
            self.activity = .idle
            self.log.append("cancelled")
        }
    }

    // MARK: Files

    /// Copies a chosen picture, recording or score into the project bundle and points the
    /// settings at it.
    public func importInput(_ url: URL) {
        guard var project else { return }
        let bundle = store.bundleURL(for: project.id)
        try? FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let kind: GenerationSource
        switch url.pathExtension.lowercased() {
        case "mid", "midi": kind = .midi
        case "png", "jpg", "jpeg", "heic", "tiff", "gif", "bmp", "webp": kind = .image
        default: kind = .audio
        }
        let name = "source." + url.pathExtension.lowercased()
        let destination = bundle.appending(path: name)
        try? FileManager.default.removeItem(at: destination)
        do {
            try FileManager.default.copyItem(at: url, to: destination)
        } catch {
            activity = .failed("cannot read \(url.lastPathComponent)")
            return
        }
        switch kind {
        case .midi:
            if let score = try? store.loadMIDI(destination) {
                project.score = score
                project.transcribed = true
                selectedTrack = score.tracks.first?.id
                log.append("MIDI: \(score.tracks.count) tracks, \(score.noteCount) notes")
            }
            project.settings.source = .midi
        case .image:
            project.settings.source = .image
            project.settings.inputFile = name
        case .audio:
            project.settings.source = .audio
            project.sourceAudio = name
        case .text:
            break
        }
        self.project = project
        undoStack.removeAll()
        redoStack.removeAll()
        _ = try? store.save(project)
        reload()
        player.score = project.score
    }

    /// A MIDI file read but not yet applied, while the parts to keep are chosen.
    public struct PendingMIDI: Identifiable {
        public let id = UUID()
        public let url: URL
        public let score: Score
    }

    public var pendingMIDI: PendingMIDI?

    /// Whether the engines-and-settings sheet is open.
    public var showModels = false

    /// Reads a Standard MIDI File into the open project, replacing its notes. A file with several
    /// parts asks which ones to keep first, so a drum track is not forced into the score.
    public func importMIDI(_ url: URL) {
        do {
            let score = try store.loadMIDI(url)
            guard score.tracks.count > 1 else {
                apply(score, from: url)
                return
            }
            pendingMIDI = PendingMIDI(url: url, score: score)
        } catch {
            activity = .failed("MIDI import failed: \(error)")
        }
    }

    /// Applies the parts chosen from `pendingMIDI`; an empty choice keeps everything. The octave
    /// and tempo are the ones the picker showed, since a transcription is often written an octave
    /// high at a nominal 120 BPM.
    public func applyMIDIImport(_ tracks: Set<UUID>, octaves: Int = 0, tempo: Int? = nil) {
        guard let pending = pendingMIDI else { return }
        pendingMIDI = nil
        var score = tracks.isEmpty ? pending.score : pending.score.restricted(to: tracks)
        score = score.movedByOctaves(octaves)
        if let tempo { score = score.withTempo(tempo) }
        apply(score, from: pending.url)
    }

    /// Puts another song's notes here, in this song's tempo and meter, as an edit that can be undone.
    /// The audio in this project is already at this tempo, so the borrowed bars must not move.
    public func adoptNotes(of song: Project) {
        guard let project, song.id != project.id else { return }
        replaceScore(
            project.score.adoptingNotes(of: song.score), reason: "the notes of \(song.title)",
            from: .track(title: song.title))
    }

    /// Replaces the open score with `score`, as an edit that can be undone. `from` is what the
    /// notes card will say about where they came from.
    public func replaceScore(_ score: Score, reason: String, from: NotesFrom = .own) {
        update {
            $0.score = score
            $0.transcribed = true
            $0.notesFrom = from
        }
        selectedTrack = score.tracks.first?.id
        log.append("replaced the score from \(reason): \(score.noteCount) notes")
    }

    private func apply(_ score: Score, from url: URL) {
        update {
            $0.score = score
            $0.transcribed = true
            $0.notesFrom = .own
        }
        selectedTrack = score.tracks.first?.id
        log.append(
            "imported \(url.lastPathComponent): \(score.tracks.count) tracks, \(score.noteCount) notes"
        )
    }

    /// Reads an ABC tune — what ACE Music and YuE2 plan, and what SheetSage writes — as the
    /// project's notes, so a melody from another source can be edited and sung here.
    public func importABC(_ url: URL) {
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            let score = try AbcScore.decode(text)
            update {
                $0.score = score
                $0.transcribed = true
                $0.notesFrom = .own
            }
            selectedTrack = score.tracks.first?.id
            log.append(
                "imported \(url.lastPathComponent): \(score.tracks.count) tracks, \(score.noteCount) notes"
            )
        } catch {
            activity = .failed("ABC import failed: \(error)")
        }
    }

    /// Takes an ABC tune straight off the clipboard — what a chat window or a sheet site hands over —
    /// so a melody can be pasted in without saving a file first.
    public func pasteABC(_ text: String) {
        guard !text.isEmpty else { return }
        do {
            let score = try AbcScore.decode(text)
            guard score.noteCount > 0 else {
                activity = .failed("ABC paste: no notes in that text")
                return
            }
            update {
                $0.score = score
                $0.transcribed = true
                $0.notesFrom = .own
            }
            selectedTrack = score.tracks.first?.id
            log.append("pasted ABC: \(score.tracks.count) tracks, \(score.noteCount) notes")
        } catch {
            activity = .failed("ABC paste failed: \(error)")
        }
    }

    /// Writes the open score where Logic Pro can open it.
    public func exportMIDI(to url: URL) {
        guard let project else { return }
        do {
            try MidiFile.encode(project.score).write(to: url, options: .atomic)
            _ = try? store.writeMIDI(project)
            log.append("wrote \(url.path)")
        } catch {
            activity = .failed("MIDI export failed: \(error)")
        }
    }

    public func exportMIDI() {
        guard let project else { return }
        _ = try? store.writeMIDI(project)
        log.append("wrote \(store.midiURL(for: project).path)")
    }

    /// Writes one part of the score as its own MIDI file, so it can be handed to another app alone.
    public func exportTrack(_ id: UUID, to url: URL) {
        guard let project, let track = project.score.tracks.first(where: { $0.id == id }) else {
            return
        }
        do {
            try MidiFile.encode(project.score.restricted(to: [id]))
                .write(to: url, options: .atomic)
            log.append("wrote \(url.lastPathComponent) (\(track.notes.count) notes)")
        } catch {
            activity = .failed("MIDI export failed: \(error)")
        }
    }

    /// Drops a part of the score, its notes with it; the audio it was transcribed from stays.
    public func removeTrack(_ id: UUID) {
        update { $0.score.tracks.removeAll { $0.id == id } }
        if selectedTrack == id { selectedTrack = project?.score.tracks.first?.id }
        log.append("removed a part")
    }

    /// Writes the notes in whatever form the next tool wants them.
    public func exportScore(as format: ScoreExport.Format, to url: URL) {
        guard let project else { return }
        do {
            try ScoreExport.write(
                project.score, format: format, title: project.title, to: url)
            log.append("wrote \(url.lastPathComponent) (\(format.label))")
        } catch {
            activity = .failed("export failed: \(error)")
        }
    }

    /// Guesses a clip's tempo and stretches it onto the project's tempo, keeping its pitch.
    public func fitClipToTempo(_ clipID: UUID, in laneID: UUID) {
        guard let project else { return }
        let bundle = store.bundleURL(for: project.id)
        guard let lane = project.arrangement.lanes.first(where: { $0.id == laneID }),
            let clip = lane.clips.first(where: { $0.id == clipID })
        else { return }
        let url =
            clip.file.hasPrefix("/")
            ? URL(fileURLWithPath: clip.file) : bundle.appending(path: clip.file)
        guard let buffer = try? AudioAssembly.read(url),
            let detected = Tempo.detectBPM(buffer)
        else {
            activity = .failed("no clear pulse in \(clip.file)")
            return
        }
        let ratio = Tempo.ratio(source: detected, target: project.score.tempoBPM)
        // A rate also rescales how much of the source the clip covers.
        updateClip(clipID, in: laneID) { clip in
            clip.rate = ratio
            if let length = clip.length { clip.length = length / ratio }
        }
        log.append(
            String(
                format: "%@: %.0f BPM → %.0f BPM (rate %.3f)", clip.file, detected,
                project.score.tempoBPM, ratio))
    }

    /// Reads the tempo of the mix and makes it the project's tempo, so clips and bars line up.
    public func detectProjectTempo() {
        guard let project, let audio = store.audioURL(for: project),
            let buffer = try? AudioAssembly.read(audio)
        else {
            activity = .failed("there is no audio to measure")
            return
        }
        guard let detected = Tempo.detectBPM(buffer) else {
            activity = .failed("no clear pulse in \(audio.lastPathComponent)")
            return
        }
        let rounded = (detected * 2).rounded() / 2
        update { $0.score.tempoBPM = rounded }
        player.score = self.project?.score ?? Score()
        log.append(String(format: "tempo: %.1f BPM", rounded))
    }

    /// Writes the arrangement as a REAPER project, so it can be finished in a DAW.
    public func exportReaperProject(to url: URL) {
        guard let project else { return }
        let bundle = store.bundleURL(for: project.id)
        let text = ReaperProject.text(
            project.arrangement, projectName: project.title, tempo: project.score.tempoBPM
        ) { name in
            name.hasPrefix("/") ? URL(fileURLWithPath: name) : bundle.appending(path: name)
        }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            log.append("wrote \(url.lastPathComponent) (\(project.arrangement.lanes.count) lanes)")
        } catch {
            activity = .failed("REAPER export failed: \(error)")
        }
    }

    /// Guesses the key of the take and remembers it, so the prompt can carry it.
    public func detectKey() {
        guard let project, let audio = store.audioURL(for: project),
            let buffer = try? AudioAssembly.read(audio)
        else {
            activity = .failed("there is no audio to measure")
            return
        }
        guard let key = KeyDetection.detect(buffer) else {
            activity = .failed("the take has no clear key")
            return
        }
        update { $0.key = key.name }
        log.append("key: \(key.name)")
    }

    /// Writes the arrangement as a DAWproject, which Bitwig, Studio One and Cubase open.
    public func exportDawProject(to url: URL) {
        guard let project else { return }
        let bundle = store.bundleURL(for: project.id)
        do {
            try DawProject.write(
                project.arrangement, title: project.title, tempo: project.score.tempoBPM,
                files: { name in
                    name.hasPrefix("/") ? URL(fileURLWithPath: name) : bundle.appending(path: name)
                },
                staging: bundle.appending(path: "dawproject-staging", directoryHint: .isDirectory),
                to: url)
            log.append("wrote \(url.lastPathComponent) (\(project.arrangement.lanes.count) lanes)")
        } catch {
            activity = .failed("DAWproject export failed: \(error)")
        }
    }

    /// Transcribes one lane's audio — a stem, usually — into its own track of the score, so the
    /// bass line can be read and edited without transcribing the whole mix again.
    public func transcribeLane(_ laneID: UUID) {
        guard let project, activity == .idle,
            let lane = project.arrangement.lanes.first(where: { $0.id == laneID }),
            let clip = lane.clips.first
        else { return }
        let bundle = store.bundleURL(for: project.id)
        let source =
            clip.file.hasPrefix("/")
            ? URL(fileURLWithPath: clip.file) : bundle.appending(path: clip.file)
        guard FileManager.default.fileExists(atPath: source.path) else {
            activity = .failed("the lane's audio is missing: \(clip.file)")
            return
        }
        activity = .transcribing
        log = []
        Task { [self] in
            do {
                let output = bundle.appending(path: "lane-\(laneID.uuidString.prefix(6)).mid")
                try await runner.transcribe(audio: source, output: output) {
                    [weak self] line in
                    Task { @MainActor in self?.log.append(line) }
                }
                let score = try store.loadMIDI(output)
                update { project in
                    var track = score.tracks.first ?? Track(name: lane.name)
                    track.name = lane.name
                    // A lane transcription lands beside the score, so nothing already edited is
                    // thrown away.
                    project.score.tracks.append(track)
                    project.transcribed = true
                    project.notesFrom = .take(n: project.takes.isEmpty ? nil : project.takes.count)
                }
                player.score = self.project?.score ?? Score()
                selectedTrack = self.project?.score.tracks.last?.id
                log.append("lane \(lane.name): \(score.noteCount) notes")
                activity = .idle
            } catch {
                activity = .failed(String(describing: error))
            }
        }
    }

    /// Uses a picture as the song's cover, which the export embeds.
    public func setCover(_ url: URL) {
        guard var project else { return }
        let bundle = store.bundleURL(for: project.id)
        let name = "cover.\(url.pathExtension.lowercased())"
        let destination = bundle.appending(path: name)
        try? FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: destination)
        do {
            try FileManager.default.copyItem(at: url, to: destination)
        } catch {
            activity = .failed("cannot read \(url.lastPathComponent)")
            return
        }
        project.coverFile = name
        self.project = project
        _ = try? store.save(project)
        replace(project)
        log.append("cover: \(url.lastPathComponent)")
    }

    /// The cover design the user last chose, kept in the defaults so every song is drawn the
    /// same way and the choice survives a relaunch.
    public var coverLayout: CoverStudio.Layout {
        get { CoverStudio.Layout.named(defaults.string(forKey: "coverLayout") ?? "") }
        set { defaults.set(newValue.id, forKey: "coverLayout") }
    }

    public var coverFace: CoverStudio.Face {
        get { CoverStudio.Face(rawValue: defaults.string(forKey: "coverFace") ?? "") ?? .grotesk }
        set { defaults.set(newValue.rawValue, forKey: "coverFace") }
    }

    /// Who the songs are by. It goes on the cover and into the exported tags, asked once.
    /// Whether a Hugging Face token is saved, for gated weights. The token itself is never held
    /// in published state: it goes straight to the file the engine reads.
    public var hasHFToken: Bool { RuntimePaths.hasHFToken }

    /// Saves or forgets the token; returns why it could not be saved, or nil.
    public func saveHFToken(_ token: String?) -> String? {
        do {
            try RuntimePaths.saveHFToken(token)
            log.append(token?.isEmpty == false ? "saved a Hugging Face token" : "forgot the token")
            return nil
        } catch {
            return "\(error)"
        }
    }

    public var artistName: String {
        get { defaults.string(forKey: "artistName") ?? "" }
        set { defaults.set(newValue, forKey: "artistName") }
    }

    /// Whether a running generation is played while it is written. Read by the header button, so
    /// it is a stored property: a computed one over the defaults would not redraw the label.
    public var liveListen = false {
        didSet { defaults.set(liveListen, forKey: "liveListenWhileGenerating") }
    }

    /// Whether a finished generation draws the song's cover straight away. One preference for
    /// every song, like remiqora's "make a cover after the song".
    public var autoCover = false {
        didSet { defaults.set(autoCover, forKey: "autoCoverAfterGenerating") }
    }

    /// Draws a cover from the title and the style line when no picture is to hand. The palette
    /// comes from the title, so a song always draws the same one.
    public func drawCover(withCaption: Bool = true) {
        guard let project else { return }
        if let reason = drawCover(for: project.id, withCaption: withCaption) {
            activity = .failed("cannot draw a cover: \(reason)")
        }
    }

    /// Draws one song's cover with the design, face and artist in the settings; returns why it
    /// could not, or nil. Both the single and the bulk run go through here.
    private func drawCover(for id: UUID, withCaption: Bool = true) -> String? {
        guard var song = projects.first(where: { $0.id == id }) else { return "no such song" }
        let bundle = store.bundleURL(for: song.id)
        let name = "cover.png"
        let palette = CoverStudio.Palette.forTitle(song.title)
        let caption = CoverStudio.caption(
            for: song.title, artist: artistName, createdAt: song.createdAt, line: song.prompt,
            withCaption: withCaption)
        do {
            try CoverStudio.write(
                caption, layout: coverLayout, face: coverFace, palette: palette,
                to: bundle.appending(path: name))
        } catch {
            return "\(error)"
        }
        song.coverFile = name
        if project?.id == song.id { project = song }
        _ = try? store.save(song)
        replace(song)
        log.append("cover drawn: \(name)")
        return nil
    }

    /// Draws a cover for every chosen song in one run and reports the count.
    public func bulkDrawCovers() {
        let chosen = selectedProjects
        guard !chosen.isEmpty else { return }
        let drew = chosen.filter { drawCover(for: $0) == nil }.count
        log.append("covers: drew \(drew) of \(chosen.count)")
    }

    /// The song's own recording, for playing it from the library without opening it.
    public func audioURL(for project: Project) -> URL? {
        guard let url = store.audioURL(for: project) else { return nil }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The picture shown for a song in the library: its cover when it has one.
    public func coverURL(for project: Project) -> URL? {
        guard let name = project.coverFile else { return nil }
        let url = store.bundleURL(for: project.id).appending(path: name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: Form

    /// Marks the song's form evenly, so the arranger has ranges to work on and the sheet reads as
    /// a song rather than an unbroken grid.
    public func suggestSections() {
        guard let project else { return }
        let bars = max(4, project.score.barCount)
        let names = ["Intro", "Verse", "Chorus", "Bridge", "Outro"]
        let count = min(names.count, max(1, bars / 4))
        let each = max(1, bars / count)
        var sections: [SongSection] = []
        var start = 1
        for index in 0..<count {
            let length = index == count - 1 ? max(1, bars - start + 1) : each
            sections.append(
                SongSection(name: names[index], startBar: start, bars: length))
            start += length
        }
        update { $0.sections = sections }
        log.append("form: \(sections.map(\.name).joined(separator: " · "))")
    }

    /// A section the user drew themselves: the form is a first guess, not a cage.
    public func addSection() {
        guard let project else { return }
        let after = project.sections.map(\.endBar).max() ?? 0
        update { $0.sections.append(SongSection(name: "Section", startBar: after + 1, bars: 4)) }
    }

    public func updateSection(_ id: UUID, _ body: (inout SongSection) -> Void) {
        update { project in
            guard let index = project.sections.firstIndex(where: { $0.id == id }) else { return }
            body(&project.sections[index])
        }
    }

    public func removeSection(_ id: UUID) {
        update { $0.sections.removeAll { $0.id == id } }
    }

    /// Points the arranger at a section instead of the playhead.
    public func focus(section: SongSection) {
        guard let project else { return }
        let seconds = project.score.seconds(
            forTicks: (section.startBar - 1) * project.score.barTicks)
        arrangerSeconds =
            Double(section.bars * project.score.beatsPerBar) * 60
            / max(1, project.score.tempoBPM)
        update { $0.arrangement.playhead = seconds }
        timelinePlayer.arrangement = self.project?.arrangement ?? Arrangement()
        log.append("working on \(section.label)")
    }

    // MARK: Playing notes in

    /// Opens the keyboard input, or closes it. A missing keyboard is reported, not hidden.
    public func toggleMidiInput() {
        if midiInput.isListening {
            midiInput.stop()
            midiInputReady = false
            log.append("keyboard input off")
            return
        }
        midiInput.onEvent = { [weak self] event in self?.handleMidi(event) }
        midiInputReady = midiInput.start()
        log.append(midiInputReady ? "keyboard input on" : "no MIDI keyboard found")
    }

    /// A note on starts a note at the playhead; the note off closes it. Both are heard as played.
    private func handleMidi(_ event: MidiInput.Event) {
        guard project != nil else { return }
        let tick = player.position
        if event.isOn {
            heldNotes[event.pitch] = tick
            player.audition(pitch: event.pitch, velocity: event.velocity)
            return
        }
        player.release(pitch: event.pitch)
        guard let start = heldNotes.removeValue(forKey: event.pitch) else { return }
        // A tap that produced no time still becomes a sixteenth, so nothing is lost.
        let length = max(player.score.ppq / 4, tick - start)
        mutateScore { score in
            if score.tracks.isEmpty {
                score.tracks = [Track(name: "Played")]
            }
            let target =
                score.tracks.firstIndex { $0.id == self.selectedTrack } ?? 0
            score.tracks[target].notes.append(
                Note(pitch: event.pitch, start: start, length: length, velocity: event.velocity))
        }
        player.score = self.project?.score ?? Score()
        if selectedTrack == nil { selectedTrack = project?.score.tracks.first?.id }
    }

    // MARK: Editing

    /// The bar the playhead is in, which is the bar a chord edit applies to.
    public var barUnderPlayhead: Int {
        let barTicks = project?.score.barTicks ?? 1920
        return max(0, player.position / max(1, barTicks))
    }

    public func mutateScore(_ body: (inout Score) -> Void) {
        update { project in
            body(&project.score)
            project.transcribed = true
        }
    }

    /// Fixes the song's length: keeps whole bars, drops what runs past them, and remembers the
    /// bar count so the next generation matches it.
    public func fixDuration(bars: Int) {
        let bars = max(1, min(999, bars))
        mutateScore { $0 = $0.trimmed(toBars: bars) }
        updateSettings { $0.bars = bars }
        player.score = project?.score ?? Score()
        log.append("length fixed to \(bars) bars")
    }
}
