import AVFoundation
import Foundation
import MusicGenerateCore
import Observation

/// The app's single source of UI state: the project library, the open project, the transport,
/// and the two long-running model steps.
@MainActor
@Observable
public final class AppModel {
    public enum Activity: Equatable {
        case idle
        case generating
        case transcribing
        case failed(String)

        public var isBusy: Bool {
            switch self {
            case .generating, .transcribing: true
            case .idle, .failed: false
            }
        }
    }

    public let paths: RuntimePaths
    public let store: ProjectStore
    private let runner: EngineRunner
    private let builder: SongBuilder

    public var projects: [Project] = []
    public var selection: UUID?
    public var project: Project?
    public var activity: Activity = .idle
    public var log: [String] = []
    public var selectedTrack: UUID?
    public var selectedNote: UUID?
    /// The piano roll's sound and playhead.
    public let player = ScorePlayer()

    public init(paths: RuntimePaths = RuntimePaths()) {
        self.paths = paths
        self.store = ProjectStore()
        self.runner = EngineRunner(paths: paths)
        self.builder = SongBuilder(runner: runner)
        reload()
        if let first = projects.first {
            selection = first.id
            project = first
            selectedTrack = first.score.tracks.first?.id
            player.score = first.score
        }
    }

    public var runtimeReady: Bool { paths.missingPieces.isEmpty }

    public func reload() {
        projects = store.list()
        if let project { selection = project.id }
    }

    public func open(_ id: UUID?) {
        selection = id
        project = projects.first { $0.id == id }
        selectedTrack = project?.score.tracks.first?.id
        selectedNote = nil
        log = []
        activity = .idle
        player.pause()
        player.score = project?.score ?? Score()
    }

    public func newProject() {
        let project = Project(title: "Untitled", prompt: "")
        _ = try? store.save(project)
        reload()
        open(project.id)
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
        body(&project)
        self.project = project
        if let index = projects.firstIndex(where: { $0.id == project.id }) {
            projects[index] = project
        }
        _ = try? store.save(project)
        if player.score != project.score { player.score = project.score }
    }

    public func updateSettings(_ body: (inout GenerationSettings) -> Void) {
        update { body(&$0.settings) }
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
        player.toggle()
    }

    /// Rewind and fast-forward, as the arrow keys do: a beat, or a bar with shift.
    public func nudgePlayhead(byBeats beats: Int) {
        guard let project else { return }
        player.nudge(beats * project.score.ppq)
    }

    // MARK: Model steps

    /// Generates the song the settings describe: a caption from text, a picture or a recording,
    /// or the score itself; in as many pieces as asked, looped, and placed before or after the
    /// recording it came from. The work itself lives in `SongBuilder`, which the command-line
    /// tool drives too.
    public func generate() {
        guard let project, activity == .idle else { return }
        activity = .generating
        log = []
        let bundle = store.bundleURL(for: project.id)

        Task { [self] in
            do {
                let outcome = try await builder.build(project: project, bundle: bundle) {
                    [weak self] line in
                    Task { @MainActor in self?.log.append(line) }
                }
                update { $0.audioFile = "audio.wav" }
                if let events = outcome.sessionEvents { adoptPlannedScore(at: events) }
                activity = .idle
            } catch {
                activity = .failed(String(describing: error))
            }
        }
    }

    /// ACE plans an ABC score before it sings; that score is the editable MIDI of the song.
    private func adoptPlannedScore(at events: URL) {
        guard let score = (try? AbcScore.score(inSessionAt: events)) ?? nil else {
            log.append("no planned score in \(events.lastPathComponent)")
            return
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
    }

    public func transcribe() {
        guard let project, activity == .idle, let audio = store.audioURL(for: project) else {
            return
        }
        activity = .transcribing
        let output = store.midiURL(for: project)
        Task { [self] in
            do {
                try await runner.transcribe(audio: audio, output: output) { [weak self] line in
                    Task { @MainActor in self?.log.append(line) }
                }
                let score = try self.store.loadMIDI(output)
                self.update {
                    $0.score = score
                    $0.transcribed = true
                }
                self.selectedTrack = score.tracks.first?.id
                self.activity = .idle
                self.log.append("MIDI: \(score.tracks.count) tracks, \(score.noteCount) notes")
            } catch {
                self.activity = .failed(String(describing: error))
            }
        }
    }

    public func cancel() {
        Task {
            await builder.cancel()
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
        _ = try? store.save(project)
        reload()
        player.score = project.score
    }

    /// Reads a Standard MIDI File into the open project, replacing its notes.
    public func importMIDI(_ url: URL) {
        do {
            let score = try store.loadMIDI(url)
            update {
                $0.score = score
                $0.transcribed = true
            }
            selectedTrack = score.tracks.first?.id
            log.append(
                "imported \(url.lastPathComponent): \(score.tracks.count) tracks, \(score.noteCount) notes"
            )
        } catch {
            activity = .failed("MIDI import failed: \(error)")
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

    // MARK: Editing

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
