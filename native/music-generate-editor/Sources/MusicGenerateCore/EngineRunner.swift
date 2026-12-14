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
        log: @escaping @Sendable (String) -> Void
    ) async throws -> URL {
        guard paths.missingPieces.isEmpty else {
            throw Failure(
                stage: "generation",
                message: "runtime incomplete: \(paths.missingPieces.joined(separator: ", "))")
        }
        let work = destination.appending(path: "generation", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        var arguments = [
            "-m", "acemusic.generate",
            "--models", paths.models.path,
            "--backend", "mlx",
            "--out", work.path,
            "--caption", caption,
            "--abc",
            "--quiet",
        ]
        if !lyrics.isEmpty { arguments += ["--lyrics", lyrics] }
        if let duration { arguments += ["--duration", String(duration)] }
        if let seed { arguments += ["--seed", String(seed)] }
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

    /// Transcribes an audio file to MIDI with MuScriptor's medium model.
    public func transcribe(
        audio: URL,
        output: URL,
        log: @escaping @Sendable (String) -> Void
    ) async throws {
        try FileManager.default.createDirectory(
            at: output.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let model = paths.hasMuscriptor ? paths.muscriptorWeights.path : "medium"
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
