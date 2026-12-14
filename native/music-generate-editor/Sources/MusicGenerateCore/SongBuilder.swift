import AVFoundation
import Foundation

/// Turns a project's settings into audio: it reads the source (text, picture, recording or
/// score), asks ACE Music V1 Flash for the pieces, stitches them, folds the loop, and places the
/// result against the recording. The app and the command-line tool both call this, so a
/// generation behaves the same either way.
public actor SongBuilder {
    public struct Outcome: Sendable {
        /// The written `audio.wav`.
        public let audio: URL
        /// ACE's session log, when it planned a score we can adopt as the song's MIDI.
        public let sessionEvents: URL?
        public let log: [String]
    }

    private let runner: EngineRunner

    public init(runner: EngineRunner) {
        self.runner = runner
    }

    public func cancel() async {
        await runner.cancel()
    }

    public func build(
        project: Project,
        bundle: URL,
        log: @escaping @Sendable (String) -> Void
    ) async throws -> Outcome {
        var lines: [String] = []
        func note(_ line: String) {
            lines.append(line)
            log(line)
        }

        let settings = project.settings
        let tempo = project.score.tempoBPM
        let total = settings.duration(tempo: tempo)
        let segments = max(1, min(8, settings.segments))

        var caption = project.prompt.isEmpty ? project.title : project.prompt
        if settings.source == .image, let name = settings.inputFile {
            let analysis = try InputAnalysis.describe(image: bundle.appending(path: name))
            caption = caption.isEmpty ? analysis.caption : "\(caption), \(analysis.caption)"
            note("image: \(analysis.summary)")
        }
        if settings.source == .audio, let name = project.sourceAudio {
            let analysis = try InputAnalysis.describe(audio: bundle.appending(path: name))
            caption = caption.isEmpty ? analysis.caption : "\(caption), \(analysis.caption)"
            note("audio: \(analysis.summary)")
        }
        let captionText = caption.isEmpty ? "Instrumental" : caption

        // A MIDI score is handed to ACE as the score to sing, instead of a caption it invents from.
        var cover: URL?
        if settings.source == .midi, !project.score.tracks.isEmpty {
            let url = bundle.appending(path: "cover.abc")
            try AbcWriter.encode(project.score, title: project.title)
                .write(to: url, atomically: true, encoding: .utf8)
            cover = url
            note("score: \(project.score.noteCount) notes handed to ACE")
        }

        var parts: [AVAudioPCMBuffer] = []
        var lastSession: URL?
        for index in 0..<segments {
            note(segments > 1 ? "segment \(index + 1)/\(segments)" : "generating")
            let produced = try await runner.generate(
                caption: captionText,
                lyrics: project.lyrics,
                duration: total.map { $0 / Double(segments) },
                seed: project.seed.map { $0 &+ index },
                destination: bundle,
                score: cover,
                wholeSong: segments > 1 || settings.loop,
                log: log
            )
            parts.append(try AudioAssembly.read(produced))
            lastSession = produced.deletingLastPathComponent().appending(path: "events.jsonl")
        }

        var audio = try AudioAssembly.concat(
            parts, crossfade: parts.count > 1 ? settings.crossfade : 0)
        if settings.loop {
            audio = try AudioAssembly.fold(audio, crossfade: max(0.02, settings.crossfade))
            note(String(format: "loop: folded %.2f s", settings.crossfade))
        }
        if settings.source == .audio, let name = project.sourceAudio, settings.placement != .replace
        {
            let source = try AudioAssembly.read(bundle.appending(path: name))
            let part =
                settings.repeatToSource
                ? try AudioAssembly.repeatPart(audio, toCover: AudioAssembly.seconds(source))
                : audio
            audio = try AudioAssembly.place(
                generated: part, source: source,
                placement: settings.placement, crossfade: max(0, settings.crossfade)
            )
            note("placed \(settings.placement.label.lowercased()) the recording")
        }

        let destination = bundle.appending(path: "audio.wav")
        try? FileManager.default.removeItem(at: destination)
        try AudioAssembly.write(audio, to: destination)
        note(String(format: "audio: %.1f s", AudioAssembly.seconds(audio)))
        return Outcome(audio: destination, sessionEvents: lastSession, log: lines)
    }
}
