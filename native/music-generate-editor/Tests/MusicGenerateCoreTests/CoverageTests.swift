import AVFoundation
import Foundation
import Testing

@testable import MusicGenerateCore

private func scratch(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(
        path: "mge-\(label)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func toneBuffer(
    _ seconds: Double, frequency: Double = 440, amplitude: Float = 0.5
) -> AVAudioPCMBuffer {
    let format = AudioAssembly.format
    let frames = AVAudioFrameCount(seconds * format.sampleRate)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    for channel in 0..<2 {
        let samples = buffer.floatChannelData![channel]
        for frame in 0..<Int(frames) {
            samples[frame] =
                amplitude * Float(sin(2 * .pi * frequency * Double(frame) / format.sampleRate))
        }
    }
    return buffer
}

/// A runtime directory with a fake interpreter that writes a short tone where the engines would.
struct FakeRuntime {
    let root: URL
    let template: URL

    init(failing: Bool = false, demucs: Bool = true) throws {
        root = try scratch("runtime")
        let fm = FileManager.default
        let bin = root.appending(path: "venv/bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        template = root.appending(path: "template.wav")
        try AudioAssembly.write(toneBuffer(1.0), to: template)
        for module in ["acemusic", "acestep", "yue2", "stable_audio_tools", "magenta_rt", "muscriptor"] {
            try fm.createDirectory(
                at: root.appending(path: "venv/lib/python3.12/site-packages/\(module)"),
                withIntermediateDirectories: true)
        }
        if demucs {
            try fm.createDirectory(
                at: root.appending(path: "venv/lib/python3.12/site-packages/demucs"),
                withIntermediateDirectories: true)
        }
        let models = root.appending(path: "models")
        for path in [
            "lm-mlx-4bit/config.json", "lm-mlx-8bit/config.json", "dit/config.json",
            "decoder/config.json", "YuE2-3B/config.json", "YuE2-Vae/config.json",
            "magenta-rt-v3/resources/musiccoca/text_encoder.tflite",
            "magenta-rt-v3/resources/spectrostream/decoder.safetensors",
            "magenta-rt-v3/mrt2_base/mrt2_base.mlxfn",
            "magenta-rt-v3/mrt3_base/mrt3_base.mlxfn", "prompt-lm/config.json",
            "muscriptor/model.safetensors", "acestep/config.json",
            "stable-audio-3/config.json",
        ] {
            let url = models.appending(path: path)
            try fm.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: url)
        }
        let script = """
            #!/bin/bash
            echo "fake engine"
            if [[ "$*" == *"NOOUT"* ]]; then
              exit 0
            fi
            if [[ "$*" == *"FEW"* ]]; then
              out=""; prev=""
              for a in "$@"; do
                if [[ "$prev" == "--out" ]]; then out="$a"; fi
                prev="$a"
              done
              mkdir -p "$out/htdemucs/track"
              cp "\(template.path)" "$out/htdemucs/track/vocals.wav"
              exit 0
            fi
            if [[ "\(failing)" == "true" ]]; then
              echo "engine failed" >&2
              exit 3
            fi
            if [[ "$4" == "FAIL" ]]; then
              echo "model failed" >&2
              exit 3
            fi
            if [[ "$4" == "EMPTY" ]]; then
              exit 0
            fi
            if [[ "$*" == *"acemusic.generate"* ]]; then
              out=""; prev=""
              for a in "$@"; do
                if [[ "$prev" == "--out" ]]; then out="$a"; fi
                prev="$a"
              done
              cp "\(template.path)" "$out/music.wav"
              exit 0
            fi
            if [[ "$*" == *"yue2.cli"* ]]; then
              out=""; id=""; prev=""
              for a in "$@"; do
                if [[ "$prev" == "--output" ]]; then out="$a"; fi
                if [[ "$prev" == "--id" ]]; then id="$a"; fi
                prev="$a"
              done
              mkdir -p "$out/$id"
              cp "\(template.path)" "$out/$id/audio.flac"
              exit 0
            fi
            if [[ "$*" == *"magenta_rt.cli"* ]]; then
              out=""; prev=""
              for a in "$@"; do
                if [[ "$prev" == "--output" ]]; then out="$a"; fi
                prev="$a"
              done
              cp "\(template.path)" "$out"
              exit 0
            fi
            if [[ "$*" == *"muscriptor"* ]]; then
              out=""; prev=""
              for a in "$@"; do
                if [[ "$prev" == "--output" ]]; then out="$a"; fi
                prev="$a"
              done
              cp "\(template.path)" "$out"
              exit 0
            fi
            if [[ "$*" == *"demucs"* ]]; then
              out=""; prev=""
              for a in "$@"; do
                if [[ "$prev" == "--out" ]]; then out="$a"; fi
                prev="$a"
              done
              mkdir -p "$out/htdemucs/track"
              for stem in vocals drums bass other; do
                cp "\(template.path)" "$out/htdemucs/track/$stem.wav"
              done
              exit 0
            fi
            if [[ "$2" == *"Describe this song"* ]]; then
              echo "CAPTION: fake caption, warm"
              echo "TITLE: Fake Title"
              exit 0
            fi
            if [[ "$2" == *"Write the lyrics for"* ]]; then
              echo "[Verse]"
              echo "first line"
              echo "[Chorus]"
              echo "second line"
              exit 0
            fi
            if [[ "$2" == *"SECTIONS:"* ]]; then
              echo "TITLE: Composed"
              echo "CAPTION: composed caption"
              echo "SECTIONS: Intro, Chorus"
              echo "[Intro]"
              echo "(instrumental)"
              echo "[Chorus]"
              echo "sing it"
              exit 0
            fi
            echo ""
            """
        let python = bin.appending(path: "python")
        try script.write(to: python, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
    }

    var paths: RuntimePaths { RuntimePaths(runtimeRoot: root) }
}

@Suite("Engine runner")
struct EngineRunnerCoverageTests {
    @Test func aceGenerationWritesAudioAndLogs() async throws {
        let runtime = try FakeRuntime()
        let destination = try scratch("bundle")
        let runner = EngineRunner(paths: runtime.paths)
        let log = LogBox()
        let produced = try await runner.generate(
            caption: "test song", lyrics: "la la", duration: 4, seed: 7,
            destination: destination, score: nil, wholeSong: true, bits: 4, steps: 8,
            cfgScale: 3.0, backend: .aceMusicFlash, log: { log.append($0) })
        #expect(FileManager.default.fileExists(atPath: produced.path))
        #expect(produced.lastPathComponent == "music.wav")
        #expect(!log.lines.isEmpty)
    }

    @Test func aceFallsBackToTheNearestInstalledWidth() async throws {
        let runtime = try FakeRuntime()
        let destination = try scratch("bundle")
        let runner = EngineRunner(paths: runtime.paths)
        let log = LogBox()
        _ = try await runner.generate(
            caption: "song", lyrics: "", duration: nil, seed: nil, destination: destination,
            bits: 16, backend: .aceMusicFlash, log: { log.append($0) })
        #expect(log.lines.contains { $0.contains("16-bit model is not installed") })
    }

    @Test func yue2GenerationWritesAudio() async throws {
        let runtime = try FakeRuntime()
        let destination = try scratch("bundle")
        let runner = EngineRunner(paths: runtime.paths)
        let score = try scratch("score").appending(path: "cover.abc")
        try "X:1\nK:C\nC D E F|\n".write(to: score, atomically: true, encoding: .utf8)
        let log = LogBox()
        let produced = try await runner.generate(
            caption: "style", lyrics: "words", duration: 10, seed: 1, destination: destination,
            score: score, cfgScale: 2.0, yueCot: "off", backend: .yue2,
            log: { log.append($0) })
        #expect(produced.lastPathComponent == "audio.flac")
        #expect(log.lines.contains { $0.contains("cot is melody") })
    }

    @Test func magentaGenerationWritesAudio() async throws {
        let runtime = try FakeRuntime()
        let destination = try scratch("bundle")
        let runner = EngineRunner(paths: runtime.paths)
        let log = LogBox()
        let produced = try await runner.generate(
            caption: "", lyrics: "", duration: nil, seed: nil, destination: destination,
            bits: 7, backend: .magentaRealTime, log: { log.append($0) })
        #expect(produced.lastPathComponent == "music.wav")
        #expect(log.lines.contains { $0.contains("not a Magenta width") })
        #expect(log.lines.contains { $0.contains("asking for 30 s") })
    }

    @Test func magentaAudioToAudioPassesInputAndRole() async throws {
        let runtime = try FakeRuntime()
        let destination = try scratch("bundle")
        let runner = EngineRunner(paths: runtime.paths)
        let input = try scratch("input").appending(path: "source.wav")
        try AudioAssembly.write(toneBuffer(1), to: input)
        let produced = try await runner.generate(
            caption: "band", lyrics: "", duration: 5, seed: nil, destination: destination,
            magentaRole: "bass", inputAudio: input, backend: .magentaRealTime3,
            log: { _ in })
        #expect(FileManager.default.fileExists(atPath: produced.path))
    }

    @Test func unavailableBackendThrows() async throws {
        let root = try scratch("missing-backend-runtime")
        let runner = EngineRunner(paths: RuntimePaths(runtimeRoot: root))
        await #expect(throws: EngineRunner.Failure.self) {
            _ = try await runner.generate(
                caption: "x", lyrics: "", duration: nil, seed: nil,
                destination: try scratch("bundle"), backend: .stableAudio3, log: { _ in })
        }
    }

    @Test func aceStepHasNoRunnerYet() async throws {
        let runtime = try FakeRuntime()
        let runner = EngineRunner(paths: runtime.paths)
        await #expect(throws: EngineRunner.Failure.self) {
            _ = try await runner.generate(
                caption: "x", lyrics: "", duration: nil, seed: nil,
                destination: try scratch("bundle"), backend: .aceStep, log: { _ in })
        }
    }

    @Test func retakeAndTranscribeProduceFiles() async throws {
        let runtime = try FakeRuntime()
        let runner = EngineRunner(paths: runtime.paths)
        let destination = try scratch("bundle")
        let produced = try await runner.retake(
            session: destination.appending(path: "session"), prefix: "X:1\n",
            destination: destination, seed: 3, steps: 4, cfgScale: 1.5, log: { _ in })
        #expect(FileManager.default.fileExists(atPath: produced.path))

        let output = try scratch("midi").appending(path: "out.mid")
        try await runner.transcribe(
            audio: runtime.template, output: output, log: { _ in })
        #expect(FileManager.default.fileExists(atPath: output.path))
        #expect(!(await runner.isBusy))
    }

    @Test func aFailedRunThrowsWithItsExitStatus() async throws {
        let runtime = try FakeRuntime(failing: true)
        let runner = EngineRunner(paths: runtime.paths)
        await #expect(throws: EngineRunner.Failure.self) {
            _ = try await runner.generate(
                caption: "x", lyrics: "", duration: nil, seed: nil,
                destination: try scratch("bundle"), backend: .aceMusicFlash, log: { _ in })
        }
    }

    @Test func cancelWhenIdleIsSafe() async throws {
        let runtime = try FakeRuntime()
        let runner = EngineRunner(paths: runtime.paths)
        await runner.cancel()
    }
}

private final class LogBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ line: String) {
        lock.lock()
        stored.append(line)
        lock.unlock()
    }
    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

@Suite("Runtime paths")
struct RuntimePathsCoverageTests {
    @Test func everyBackendIsReadyWithAFullRuntime() throws {
        let runtime = try FakeRuntime()
        let paths = runtime.paths
        #expect(paths.isReachable)
        #expect(paths.missingPieces.isEmpty)
        for backend in GenerationBackend.allCases {
            let status = paths.status(of: backend)
            #expect(status.isAvailable, "\(backend) missing \(status.missing)")
            #expect(status.summary == "Ready")
        }
        #expect(paths.backendStatuses.count == GenerationBackend.allCases.count)
        #expect(paths.installedLanguageModelWidths == [4, 8])
        #expect(paths.hasMuscriptorWeights)
        #expect(paths.hasMuscriptor)
        #expect(paths.location == runtime.root.path)
    }

    @Test func missingPiecesAreNamed() throws {
        let root = try scratch("empty-runtime")
        let paths = RuntimePaths(runtimeRoot: root)
        #expect(!paths.isReachable)
        let status = paths.status(of: .yue2)
        #expect(!status.isAvailable)
        #expect(status.missing.contains("venv"))
        #expect(status.missing.contains("yue2 package"))
        #expect(status.missing.contains("models/YuE2-3B"))
        #expect(status.summary.hasPrefix("Not installed:"))
    }

    @Test func modelAndLibraryLocationsAreUnderTheRoot() throws {
        let paths = RuntimePaths(runtimeRoot: URL(fileURLWithPath: "/example/root"))
        #expect(paths.python.path.hasPrefix("/example/root/venv/bin/python"))
        #expect(paths.languageModel.lastPathComponent == "lm-mlx-4bit")
        #expect(paths.drafter.lastPathComponent == "drafter")
        #expect(paths.dit.lastPathComponent == "dit")
        #expect(paths.decoder.lastPathComponent == "decoder")
        #expect(paths.yue2Model.lastPathComponent == "YuE2-3B")
        #expect(paths.yue2Vae.lastPathComponent == "YuE2-Vae")
        #expect(paths.magentaHome.lastPathComponent == "models")
        #expect(paths.magentaRoot.lastPathComponent == "magenta-rt-v3")
        #expect(paths.muscriptorWeights.lastPathComponent == "model.safetensors")
        #expect(RuntimePaths.library.lastPathComponent == "MusicGenerateEditor")
    }

    @Test func savedRootAndTokenReadBack() {
        // Read-only checks: no writes to the user's Application Support here.
        _ = RuntimePaths.savedRoot
        _ = RuntimePaths.hfToken
        _ = RuntimePaths.hasHFToken
    }
}

@Suite("Input analysis")
struct InputAnalysisCoverageTests {
    @Test func describesAColourPicture() throws {
        let dir = try scratch("analysis")
        let image = dir.appending(path: "cover.png")
        try CoverStudio.write(
            title: "Warm Red", subtitle: "test", palette: .forTitle("Warm Red"),
            size: 64, to: image)
        let result = try InputAnalysis.describe(image: image)
        #expect(!result.summary.isEmpty)
        #expect(result.caption.contains("instrumental"))
        #expect(result.detail.count == 4)
    }

    @Test func describesGreyAndDarkPictures() throws {
        let dir = try scratch("analysis")
        let palette = CoverStudio.Palette(top: (0.05, 0.05, 0.05), bottom: (0.05, 0.05, 0.05), ink: (1, 1, 1))
        let image = dir.appending(path: "dark.png")
        try CoverStudio.write(
            CoverStudio.Caption(title: "Dark"), layout: .classic, face: .grotesk,
            palette: palette, size: 64, to: image)
        let result = try InputAnalysis.describe(image: image)
        #expect(result.summary.contains("dark") || result.summary.contains("mid-tone"))
    }

    @Test func aCorruptPictureThrows() throws {
        let dir = try scratch("analysis")
        let bad = dir.appending(path: "bad.png")
        try Data("not an image".utf8).write(to: bad)
        #expect(throws: (any Error).self) { _ = try InputAnalysis.describe(image: bad) }
    }

    @Test func describesARecording() throws {
        let dir = try scratch("analysis")
        let audio = dir.appending(path: "tone.wav")
        try AudioAssembly.write(toneBuffer(2), to: audio)
        let result = try InputAnalysis.describe(audio: audio)
        #expect(!result.summary.isEmpty)
        #expect(result.caption.contains("continuing the mood"))
        #expect(result.detail.contains { $0.contains("spectral centroid") })
    }

    @Test func describesAShortQuietRecording() throws {
        let dir = try scratch("analysis")
        let audio = dir.appending(path: "short.wav")
        try AudioAssembly.write(toneBuffer(0.02, amplitude: 0.01), to: audio)
        let result = try InputAnalysis.describe(audio: audio)
        #expect(result.summary.contains("quiet"))
        #expect(result.detail.contains { $0.contains("spectral centroid n/a") })
    }

    @Test func aCorruptRecordingThrows() throws {
        let dir = try scratch("analysis")
        let bad = dir.appending(path: "bad.wav")
        try Data("not audio".utf8).write(to: bad)
        #expect(throws: (any Error).self) { _ = try InputAnalysis.describe(audio: bad) }
    }
}

@Suite("Song builder")
struct SongBuilderCoverageTests {
    private func project(_ settings: GenerationSettings) -> Project {
        Project(
            title: "Test Song", prompt: "warm synth", lyrics: "",
            score: Score(
                tracks: [
                    Track(
                        name: "Vocal",
                        notes: [Note(pitch: 60, start: 0, length: 480)])
                ]),
            settings: settings)
    }

    @Test func textGenerationWritesAudio() async throws {
        let runtime = try FakeRuntime()
        let bundle = try scratch("bundle")
        let builder = SongBuilder(runner: EngineRunner(paths: runtime.paths))
        var settings = GenerationSettings()
        settings.seconds = 2
        let outcome = try await builder.build(
            project: project(settings), bundle: bundle, log: { _ in })
        #expect(FileManager.default.fileExists(atPath: outcome.audio.path))
        #expect(outcome.sessionEvents?.lastPathComponent == "events.jsonl")
        #expect(!outcome.log.isEmpty)
    }

    @Test func segmentsAndLoopAreFittedToTheAskedLength() async throws {
        let runtime = try FakeRuntime()
        let bundle = try scratch("bundle")
        let builder = SongBuilder(runner: EngineRunner(paths: runtime.paths))
        var settings = GenerationSettings()
        settings.seconds = 3
        settings.segments = 2
        settings.loop = true
        settings.crossfade = 0.05
        let outcome = try await builder.build(
            project: project(settings), bundle: bundle, log: { _ in })
        let seconds = AudioAssembly.seconds(try AudioAssembly.read(outcome.audio))
        #expect(abs(seconds - 3) < 0.1)
        #expect(outcome.log.contains { $0.contains("loop: folded") })
        #expect(outcome.log.contains { $0.contains("segment 2/2") })
    }

    @Test func imageSourceAnalysesThePicture() async throws {
        let runtime = try FakeRuntime()
        let bundle = try scratch("bundle")
        let builder = SongBuilder(runner: EngineRunner(paths: runtime.paths))
        let image = bundle.appending(path: "source.png")
        try CoverStudio.write(
            title: "Cover", subtitle: "", palette: .forTitle("Cover"), size: 64, to: image)
        var settings = GenerationSettings()
        settings.source = .image
        settings.inputFile = "source.png"
        settings.seconds = 1
        let outcome = try await builder.build(
            project: project(settings), bundle: bundle, log: { _ in })
        #expect(outcome.log.contains { $0.hasPrefix("image:") })
    }

    @Test func audioSourceAnalysesAndPlacesTheRecording() async throws {
        let runtime = try FakeRuntime()
        let bundle = try scratch("bundle")
        let builder = SongBuilder(runner: EngineRunner(paths: runtime.paths))
        let source = bundle.appending(path: "source.wav")
        try AudioAssembly.write(toneBuffer(1), to: source)
        var settings = GenerationSettings()
        settings.source = .audio
        settings.seconds = 1
        settings.placement = .after
        settings.repeatToSource = true
        settings.crossfade = 0.02
        var song = project(settings)
        song.sourceAudio = "source.wav"
        let outcome = try await builder.build(project: song, bundle: bundle, log: { _ in })
        #expect(outcome.log.contains { $0.hasPrefix("audio:") })
        #expect(outcome.log.contains { $0.contains("placed after") })
        let seconds = AudioAssembly.seconds(try AudioAssembly.read(outcome.audio))
        #expect(seconds > 1.9)
    }

    @Test func midiSourceHandsTheScoreToTheEngine() async throws {
        let runtime = try FakeRuntime()
        let bundle = try scratch("bundle")
        let builder = SongBuilder(runner: EngineRunner(paths: runtime.paths))
        var settings = GenerationSettings()
        settings.source = .midi
        settings.seconds = 1
        settings.keyScale = "A minor"
        let outcome = try await builder.build(
            project: project(settings), bundle: bundle, log: { _ in })
        #expect(outcome.log.contains { $0.contains("score:") })
        #expect(outcome.log.contains { $0.contains("key:") })
    }

    @Test func magentaSkipsTheScoreAndContinuesFromARecording() async throws {
        let runtime = try FakeRuntime()
        let bundle = try scratch("bundle")
        let builder = SongBuilder(runner: EngineRunner(paths: runtime.paths))
        let source = bundle.appending(path: "source.wav")
        try AudioAssembly.write(toneBuffer(1), to: source)
        var settings = GenerationSettings()
        settings.source = .audio
        settings.backend = .magentaRealTime3
        settings.magentaRole = .drums
        settings.seconds = 1
        settings.singNotes = true
        var song = project(settings)
        song.sourceAudio = "source.wav"
        let outcome = try await builder.build(project: song, bundle: bundle, log: { _ in })
        #expect(!outcome.log.contains { $0.contains("score:") })
    }

    @Test func magenta3WithoutARecordingSaysSo() async throws {
        let runtime = try FakeRuntime()
        let bundle = try scratch("bundle")
        let builder = SongBuilder(runner: EngineRunner(paths: runtime.paths))
        var settings = GenerationSettings()
        settings.backend = .magentaRealTime3
        settings.seconds = 1
        let outcome = try await builder.build(
            project: project(settings), bundle: bundle, log: { _ in })
        #expect(outcome.log.contains { $0.contains("continues on its own") })
    }

    @Test func yue2BackendRuns() async throws {
        let runtime = try FakeRuntime()
        let bundle = try scratch("bundle")
        let builder = SongBuilder(runner: EngineRunner(paths: runtime.paths))
        var settings = GenerationSettings()
        settings.backend = .yue2
        settings.seconds = 1
        settings.yueCot = .melody
        let outcome = try await builder.build(
            project: project(settings), bundle: bundle, log: { _ in })
        #expect(FileManager.default.fileExists(atPath: outcome.audio.path))
    }

    @Test func cancelIsSafe() async throws {
        let runtime = try FakeRuntime()
        let builder = SongBuilder(runner: EngineRunner(paths: runtime.paths))
        await builder.cancel()
    }
}

@Suite("Arranger coverage")
struct ArrangerCoverageTests {
    @Test func addPartCreatesALane() async throws {
        let runtime = try FakeRuntime()
        let bundle = try scratch("bundle")
        let arranger = Arranger(runner: EngineRunner(paths: runtime.paths), paths: runtime.paths)
        let request = Arranger.Request(
            task: .addPart, part: .drums, prompt: "tight groove", seconds: 2, start: 1,
            seed: 4, bits: 8, steps: 8, cfgScale: 2)
        let result = try await arranger.run(
            request, bundle: bundle, score: nil, backend: .aceMusicFlash, log: { _ in })
        #expect(FileManager.default.fileExists(atPath: result.audio.path))
        #expect(result.lane.name == "Drums")
        #expect(result.lane.hue == 0.08)
        #expect(result.lane.clips.first?.start == 1)
        #expect(!result.log.isEmpty)
    }

    @Test func coverTaskWritesTheScore() async throws {
        let runtime = try FakeRuntime()
        let bundle = try scratch("bundle")
        let arranger = Arranger(runner: EngineRunner(paths: runtime.paths), paths: runtime.paths)
        let score = Score(tracks: [Track(name: "Lead", notes: [Note(pitch: 60, start: 0, length: 480)])])
        let request = Arranger.Request(task: .cover, prompt: "indie", seconds: 2)
        let result = try await arranger.run(
            request, bundle: bundle, score: score, backend: .aceMusicFlash, log: { _ in })
        #expect(result.log.contains { $0.hasPrefix("cover:") })
        #expect(result.lane.name == Arranger.Task.cover.label)
    }

    @Test func requestCaptionAndVariantNames() {
        #expect(Arranger.Request(task: .addPart, prompt: "  ", seconds: 1).caption == "Instrumental")
        #expect(
            Arranger.Request(task: .addPart, part: .bass, prompt: "", seconds: 1).caption
                == Arranger.Part.bass.caption)
        #expect(
            Arranger.Request(task: .addPart, part: .bass, prompt: "funk", seconds: 1).caption
                == "warm sub bass line, funk")
        #expect(Arranger.variantName("Drums", index: 0, of: 1) == "Drums")
        #expect(Arranger.variantName("Drums", index: 1, of: 2) == "Drums B")
        #expect(Arranger.variantName("Drums", index: 99, of: 3) == "Drums Z")
        #expect(Arranger.Part.allCases.filter(\.isRhythmic).map(\.label) == ["Drums", "Percussion"])
        for task in Arranger.Task.allCases {
            #expect(!task.label.isEmpty && !task.detail.isEmpty)
        }
        for part in Arranger.Part.allCases {
            #expect(!part.caption.isEmpty)
        }
    }
}

@Suite("Daw project")
struct DawProjectCoverageTests {
    @Test func xmlHoldsTracksClipsAndColours() {
        let arrangement = Arrangement(lanes: [
            Lane(
                name: "A & B",
                clips: [
                    Clip(file: "a.wav", start: 1, offset: 0.5, length: 2, gain: 0.8)
                ],
                hue: 0.1),
            Lane(name: "Second", muted: true, solo: true, hue: 0.9),
        ])
        let xml = DawProject.xml(
            arrangement, title: "T", tempo: 120,
            files: { URL(fileURLWithPath: "/tmp/\($0)") })
        #expect(xml.contains("A &amp; B"))
        #expect(xml.contains("duration=\"4.000000\""))
        #expect(xml.contains("playStart=\"1.000000\""))
        #expect(xml.contains("value=\"0.800000\""))
        #expect(xml.contains("name=\"MusicGenerateEditor\""))
        // Every hue branch renders a saturated colour.
        for hue in stride(from: 0.0, to: 1.0, by: 1.0 / 12) {
            let one = DawProject.xml(
                Arrangement(lanes: [Lane(name: "H", hue: hue)]), title: "T", tempo: 120,
                files: { URL(fileURLWithPath: $0) })
            #expect(one.contains("color=\"FF"))
        }
    }

    @Test func writePacksAZip() throws {
        let dir = try scratch("daw")
        let out = dir.appending(path: "project.dawproject")
        let staging = dir.appending(path: "staging")
        try DawProject.write(
            Arrangement(lanes: [Lane(name: "A", clips: [Clip(file: "a.wav", length: 1)])]),
            title: "Song", tempo: 90, files: { URL(fileURLWithPath: "/tmp/\($0)") },
            staging: staging, to: out)
        #expect(FileManager.default.fileExists(atPath: out.path))
        #expect(!FileManager.default.fileExists(atPath: staging.path))
    }
}

@Suite("Stem splitter")
struct StemSplitterCoverageTests {
    @Test func splitsIntoFourStems() async throws {
        let runtime = try FakeRuntime()
        let splitter = StemSplitter(paths: runtime.paths)
        #expect(await splitter.isAvailable)
        let destination = try scratch("stems")
        let stems = try await splitter.split(
            audio: runtime.template, destination: destination, log: { _ in })
        #expect(stems.count == 4)
        #expect(Set(stems.keys) == Set(StemSplitter.Stem.allCases))
        #expect(StemSplitter.Stem.vocals.label == "Vocals")
    }

    @Test func missingDemucsIsReported() async throws {
        let runtime = try FakeRuntime(demucs: false)
        let splitter = StemSplitter(paths: runtime.paths)
        #expect(!(await splitter.isAvailable))
        await #expect(throws: StemSplitter.Failure.self) {
            _ = try await splitter.split(
                audio: runtime.template, destination: try scratch("stems"), log: { _ in })
        }
        await splitter.cancel()
    }

    @Test func stemsInFindsWavFiles() throws {
        let dir = try scratch("stems")
        let nested = dir.appending(path: "a/b")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data().write(to: nested.appending(path: "vocals.wav"))
        try Data().write(to: nested.appending(path: "noise.wav"))
        #expect(Set(StemSplitter.stems(in: dir).keys) == [.vocals])
    }
}

@Suite("Prompt assistant coverage")
struct PromptAssistantCoverageTests {
    @Test func expandWritesLyricsAndComposes() async throws {
        let runtime = try FakeRuntime()
        let assistant = PromptAssistant(paths: runtime.paths)
        #expect(await assistant.isAvailable)
        let expanded = try await assistant.expand(idea: "rain", lyrics: true)
        #expect(expanded.caption == "fake caption, warm")
        #expect(expanded.title == "Fake Title")
        let lyrics = try await assistant.writeLyrics(idea: "rain", sections: [])
        #expect(lyrics.hasPrefix("[Verse]"))
        let composed = try await assistant.compose(idea: "rain")
        #expect(composed.title == "Composed")
        await assistant.cancel()
    }

    @Test func unavailableAssistantThrows() async throws {
        let root = try scratch("no-prompt-runtime")
        let assistant = PromptAssistant(paths: RuntimePaths(runtimeRoot: root))
        await #expect(throws: PromptAssistant.Failure.self) {
            _ = try await assistant.expand(idea: "rain", lyrics: false)
        }
        await #expect(throws: PromptAssistant.Failure.self) {
            _ = try await assistant.writeLyrics(idea: "rain", sections: [])
        }
        await #expect(throws: PromptAssistant.Failure.self) {
            _ = try await assistant.compose(idea: "rain")
        }
    }

    @Test func failingModelThrows() async throws {
        let runtime = try FakeRuntime()
        let assistant = PromptAssistant(paths: runtime.paths)
        await #expect(throws: PromptAssistant.Failure.self) {
            _ = try await assistant.expand(idea: "FAIL", lyrics: false)
        }
        await #expect(throws: PromptAssistant.Failure.self) {
            _ = try await assistant.writeLyrics(idea: "FAIL", sections: [])
        }
        await #expect(throws: PromptAssistant.Failure.self) {
            _ = try await assistant.compose(idea: "FAIL")
        }
    }

    @Test func emptyReplyThrows() async throws {
        let runtime = try FakeRuntime()
        let assistant = PromptAssistant(paths: runtime.paths)
        await #expect(throws: PromptAssistant.Failure.self) {
            _ = try await assistant.compose(idea: "EMPTY")
        }
    }

    @Test func parseLyricsDropsChatter() {
        let text = "Sure! Here are the lyrics:\n[Verse]\none\ntwo\n[Chorus]\nthree\n\n\n"
        #expect(PromptAssistant.parseLyrics(text) == "[Verse]\none\ntwo\n[Chorus]\nthree")
        #expect(PromptAssistant.parseLyrics("no headers") == "")
    }
}
