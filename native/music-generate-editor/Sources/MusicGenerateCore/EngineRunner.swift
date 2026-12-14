import Foundation

/// Runs the two reference model programs: ACE Music V1 Flash writes the song, MuScriptor
/// turns it into MIDI. Both are driven as subprocesses of one uv environment, so the app
/// itself stays a plain Swift binary.
public actor EngineRunner {
    public struct Failure: Error, CustomStringConvertible {
        public let stage: String
        public let message: String
        public var description: String { "\(stage): \(message)" }
    }

    private let paths: RuntimePaths
    private var running: Process?

    public init(paths: RuntimePaths) {
        self.paths = paths
    }

    public var isBusy: Bool { running?.isRunning ?? false }

    public func cancel() {
        running?.terminate()
        running = nil
    }

    /// Generates one song into `destination` and returns the audio file.
    ///
    /// `score` is an ABC file the model sings instead of writing its own (a cover), which is how
    /// a MIDI score becomes audio. `wholeSong` renders once after the last token instead of
    /// streaming windows, which keeps a long or split generation in one piece.
    public func generate(
        caption: String,
        lyrics: String,
        duration: Double?,
        seed: Int?,
        destination: URL,
        score: URL? = nil,
        wholeSong: Bool = false,
        bits: Int = 8,
        steps: Int? = nil,
        cfgScale: Double? = nil,
        backend: GenerationBackend = .aceMusicFlash,
        log: @escaping @Sendable (String) -> Void
    ) async throws -> URL {
        let status = paths.status(of: backend)
        guard status.isAvailable else {
            throw Failure(
                stage: "generation",
                message:
                    "\(backend.label) is not installed here: \(status.missing.joined(separator: ", "))"
            )
        }
        guard backend == .aceMusicFlash else {
            throw Failure(
                stage: "generation",
                message: "\(backend.label) has no runner in this app yet")
        }
        let work = destination.appending(path: "generation", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        // The width is a folder, so a width that is not installed would fail the run; take the
        // nearest installed one and say so instead of letting the engine die on a missing path.
        let installed = paths.installedLanguageModelWidths
        let width =
            installed.contains(bits)
            ? bits
            : installed.min { abs($0 - bits) < abs($1 - bits) } ?? bits
        if width != bits { log("quality: \(bits)-bit model is not installed; using \(width)-bit") }
        var arguments = [
            "-m", "acemusic.generate",
            "--models", paths.models.path,
            "--backend", "mlx",
            "--out", work.path,
            "--caption", caption,
            "--abc",
            "--bits", String(width),
            "--quiet",
        ]
        if !lyrics.isEmpty { arguments += ["--lyrics", lyrics] }
        if let duration { arguments += ["--duration", String(duration)] }
        if let seed { arguments += ["--seed", String(seed)] }
        if let steps { arguments += ["--steps", String(steps)] }
        if let cfgScale { arguments += ["--cfg-scale", String(cfgScale)] }
        if let score { arguments += ["--score", score.path] }
        if wholeSong { arguments += ["--whole-song"] }
        try await run(arguments, stage: "generation", log: log)

        let produced = newestFile(named: "music.wav", under: work)
        guard let produced else {
            throw Failure(
                stage: "generation", message: "no music.wav was written under \(work.path)")
        }
        return produced
    }

    /// Redoes a saved engine session from a byte-exact prefix of the score it wrote: the opening of
    /// the take's own score is kept and the rest is written again (`acemusic` `fork_score`).
    public func retake(
        session: URL,
        prefix: String,
        destination: URL,
        seed: Int? = nil,
        bits: Int = 8,
        steps: Int? = nil,
        cfgScale: Double? = nil,
        log: @escaping @Sendable (String) -> Void
    ) async throws -> URL {
        let status = paths.status(of: .aceMusicFlash)
        guard status.isAvailable else {
            throw Failure(
                stage: "generation",
                message:
                    "ACE Music V1 Flash is not installed here: \(status.missing.joined(separator: ", "))"
            )
        }
        let work = destination.appending(path: "generation", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let installed = paths.installedLanguageModelWidths
        let width =
            installed.contains(bits)
            ? bits : installed.min { abs($0 - bits) < abs($1 - bits) } ?? bits
        var arguments = [
            "-m", "acemusic.generate",
            "--models", paths.models.path,
            "--backend", "mlx",
            "--out", work.path,
            "--retake", session.path,
            "--abc-prefix", prefix,
            "--bits", String(width),
            "--quiet",
        ]
        if let seed { arguments += ["--seed", String(seed)] }
        if let steps { arguments += ["--steps", String(steps)] }
        if let cfgScale { arguments += ["--cfg-scale", String(cfgScale)] }
        try await run(arguments, stage: "generation", log: log)
        guard let produced = newestFile(named: "music.wav", under: work) else {
            throw Failure(
                stage: "generation", message: "no music.wav was written under \(work.path)")
        }
        return produced
    }

    /// Transcribes an audio file to MIDI with MuScriptor's medium model.
    public func transcribe(
        audio: URL,
        output: URL,
        log: @escaping @Sendable (String) -> Void
    ) async throws {
        try FileManager.default.createDirectory(
            at: output.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let model = paths.hasMuscriptorWeights ? paths.muscriptorWeights.path : "medium"
        try await run(
            [
                "-m", "muscriptor", "transcribe", audio.path, "--output", output.path,
                "--model", model, "--device", "mps", "--format", "midi",
            ],
            stage: "transcription",
            log: log
        )
        guard FileManager.default.fileExists(atPath: output.path) else {
            throw Failure(stage: "transcription", message: "no MIDI was written to \(output.path)")
        }
    }

    private func run(
        _ arguments: [String],
        stage: String,
        log: @escaping @Sendable (String) -> Void
    ) async throws {
        let process = Process()
        process.executableURL = paths.python
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONUNBUFFERED"] = "1"
        environment["HF_HOME"] = paths.runtimeRoot.appending(path: "hf").path
        environment["TOKENIZERS_PARALLELISM"] = "false"
        // A gated repository (MuScriptor's weights) needs the user's own token to download.
        if let token = RuntimePaths.hfToken { environment["HF_TOKEN"] = token }
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        running = process

        try process.run()
        let handle = pipe.fileHandleForReading
        for try await line in handle.bytes.lines {
            log(line)
        }
        process.waitUntilExit()
        running = nil
        guard process.terminationStatus == 0 else {
            throw Failure(stage: stage, message: "exit status \(process.terminationStatus)")
        }
    }

    private func newestFile(named name: String, under root: URL) -> URL? {
        guard
            let walker = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [.contentModificationDateKey]
            )
        else { return nil }
        var best: (URL, Date)?
        for case let url as URL in walker where url.lastPathComponent == name {
            let date =
                (try? url.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate) ?? .distantPast
            if best == nil || date > best!.1 { best = (url, date) }
        }
        return best?.0
    }
}
