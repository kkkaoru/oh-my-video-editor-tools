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
        yueCot: String? = nil,
        magentaRole: String? = nil,
        inputAudio: URL? = nil,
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
        let work = destination.appending(path: "generation", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        switch backend {
        case .aceMusicFlash:
            return try await generateACE(
                caption: caption, lyrics: lyrics, duration: duration, seed: seed, work: work,
                score: score, wholeSong: wholeSong, bits: bits, steps: steps, cfgScale: cfgScale,
                log: log)
        case .yue2:
            return try await generateYuE2(
                caption: caption, lyrics: lyrics, seed: seed, work: work, score: score,
                cfgScale: cfgScale, cot: yueCot ?? "full", log: log)
        case .magentaRealTime, .magentaRealTime3:
            return try await generateMagenta(
                caption: caption, duration: duration, work: work, bits: bits,
                role: magentaRole, inputAudio: inputAudio, isA2A: backend == .magentaRealTime3,
                log: log)
        case .aceStep, .stableAudio3:
            throw Failure(
                stage: "generation",
                message: "\(backend.label) has no runner in this app yet")
        }
    }

    private func generateACE(
        caption: String,
        lyrics: String,
        duration: Double?,
        seed: Int?,
        work: URL,
        score: URL?,
        wholeSong: Bool,
        bits: Int,
        steps: Int?,
        cfgScale: Double?,
        log: @escaping @Sendable (String) -> Void
    ) async throws -> URL {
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

    /// YuE2 plans an ABC score from style and lyrics, then renders it. Its CLI reads the lyrics
    /// from a file and writes `audio.flac` under `<output>/<id>`.
    private func generateYuE2(
        caption: String,
        lyrics: String,
        seed: Int?,
        work: URL,
        score: URL?,
        cfgScale: Double?,
        cot: String,
        log: @escaping @Sendable (String) -> Void
    ) async throws -> URL {
        let take = "take-\(UUID().uuidString.prefix(8))"
        let lyricsURL = work.appending(path: "\(take).lyrics.txt")
        try lyrics.write(to: lyricsURL, atomically: true, encoding: .utf8)
        let mode = score != nil && cot == "off" ? "melody" : cot
        if score != nil && cot == "off" {
            log("yue2: a handed score needs a planned melody, so cot is melody instead of off")
        }
        var arguments = [
            "-m", "yue2.cli", "generate",
            "--model", paths.yue2Model.path,
            "--vae", paths.yue2Vae.path,
            "--output", work.path,
            "--id", take,
            "--style", caption,
            "--lyrics-file", lyricsURL.path,
            "--cot", mode,
            "--quiet",
        ]
        if let score { arguments += ["--abc-file", score.path] }
        if let seed { arguments += ["--seed", String(seed)] }
        if let cfgScale { arguments += ["--cfg-scale", String(cfgScale)] }
        try await run(
            arguments, stage: "generation", environment: ["YUE2_KIT": paths.runtimeRoot.path],
            log: log)
        let produced = work.appending(path: take).appending(path: "audio.flac")
        guard FileManager.default.fileExists(atPath: produced.path) else {
            throw Failure(
                stage: "generation", message: "no audio.flac was written under \(work.path)")
        }
        return produced
    }

    /// Magenta RealTime renders with MLX; the third model is audio-to-audio and takes the
    /// recording plus an optional role (bass, drums, other).
    private func generateMagenta(
        caption: String,
        duration: Double?,
        work: URL,
        bits: Int,
        role: String?,
        inputAudio: URL?,
        isA2A: Bool,
        log: @escaping @Sendable (String) -> Void
    ) async throws -> URL {
        let output = work.appending(path: "music.wav")
        let supported = [2, 3, 4, 5, 6, 8, 16, 32]
        let width = supported.contains(bits) ? bits : 8
        if width != bits { log("quality: \(bits)-bit is not a Magenta width; using \(width)-bit") }
        var arguments = [
            "-m", "magenta_rt.cli", "mlx", "generate",
            "--model", isA2A ? "mrt3_base" : "mrt2_base",
            "--prompt", caption.isEmpty ? "instrumental" : caption,
            "--bits", String(width),
            "--output", output.path,
        ]
        if isA2A {
            arguments += ["--use-a2a"]
            if let inputAudio { arguments += ["--input-audio", inputAudio.path] }
            if let role, !role.isEmpty { arguments += ["--role", role] }
        }
        if let duration {
            arguments += ["--duration", String(duration)]
        } else if !isA2A {
            arguments += ["--duration", "30"]
            log("length: Magenta RealTime 2 has no auto length; asking for 30 s")
        }
        try await run(
            arguments, stage: "generation",
            environment: ["MAGENTA_HOME": paths.magentaHome.path], log: log)
        guard FileManager.default.fileExists(atPath: output.path) else {
            throw Failure(
                stage: "generation", message: "no music.wav was written to \(output.path)")
        }
        return output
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
        environment extra: [String: String] = [:],
        log: @escaping @Sendable (String) -> Void
    ) async throws {
        let process = Process()
        process.executableURL = paths.python
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONUNBUFFERED"] = "1"
        environment["HF_HOME"] = paths.runtimeRoot.appending(path: "hf").path
        environment["TOKENIZERS_PARALLELISM"] = "false"
        for (key, value) in extra { environment[key] = value }
        // A gated repository (MuScriptor's weights) needs the user's own token to download.
        if let token = RuntimePaths.hfToken { environment["HF_TOKEN"] = token }
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        running = process

        try process.run()
        // Close the parent's write end so the read loop sees EOF once the child exits,
        // even when several processes are spawned concurrently.
        try? pipe.fileHandleForWriting.close()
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
