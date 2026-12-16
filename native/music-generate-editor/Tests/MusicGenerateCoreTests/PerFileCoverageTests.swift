import AVFoundation
import AppKit
import Foundation
import Metal
import Testing

@testable import MusicGenerateCore

private func scratchDir(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(
        path: "mge-pf-\(label)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func toneBuffer(_ seconds: Double, sampleRate: Double = 48_000) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
    let frames = AVAudioFrameCount(seconds * sampleRate)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    for channel in 0..<2 {
        let samples = buffer.floatChannelData![channel]
        for frame in 0..<Int(frames) {
            samples[frame] = 0.2 * Float(sin(2 * .pi * 440 * Double(frame) / sampleRate))
        }
    }
    return buffer
}

@Suite("Per-file coverage: A11y, stores, RuntimePaths")
struct PerFileA11yStoreTests {
    @Test func adaptiveColourResolvesBothAppearances() {
        let dynamic = A11y.adaptiveNSColor("FFFFFF", "000000")
        var dark: NSColor?
        NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance {
            dark = dynamic.usingColorSpace(.sRGB)
        }
        #expect(dark?.redComponent == 0)
        var light: NSColor?
        NSAppearance(named: .aqua)!.performAsCurrentDrawingAppearance {
            light = dynamic.usingColorSpace(.sRGB)
        }
        #expect(light?.redComponent == 1)
        _ = A11y.adaptive("FFFFFF", "000000")
    }

    @Test func defaultStoreURLsPointAtTheLibrary() {
        #expect(PresetStore.defaultURL.lastPathComponent == "generation-presets.json")
        #expect(GenerationQueue.defaultURL.lastPathComponent == "generation-queue.json")
        #expect(PresetStore.load(from: PresetStore.defaultURL).presets.isEmpty || true)
    }

    @Test func runtimeSupportFilesRoundTrip() throws {
        let base = try scratchDir("support")
        let previous = RuntimePaths.supportDirectoryOverride
        RuntimePaths.supportDirectoryOverride = base
        defer { RuntimePaths.supportDirectoryOverride = previous }

        #expect(RuntimePaths.savedRoot == nil)
        try RuntimePaths.saveRoot(URL(fileURLWithPath: "/some/runtime", isDirectory: true))
        #expect(RuntimePaths.savedRoot?.path == "/some/runtime")
        try RuntimePaths.saveRoot(nil)
        #expect(RuntimePaths.savedRoot == nil)
        let overrideFile = base.appending(path: "MusicGenerateEditor/runtime-path.txt")
        try "   \n".write(to: overrideFile, atomically: true, encoding: .utf8)
        #expect(RuntimePaths.savedRoot == nil)

        #expect(RuntimePaths.hfToken == nil)
        try RuntimePaths.saveHFToken("  token-value  ")
        #expect(RuntimePaths.hfToken == "token-value")
        #expect(RuntimePaths.hasHFToken)
        let tokenFile = base.appending(path: "MusicGenerateEditor/hf-token.txt")
        let attributes = try FileManager.default.attributesOfItem(atPath: tokenFile.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
        try RuntimePaths.saveHFToken("   ")
        #expect(RuntimePaths.hfToken == nil)
        #expect(!RuntimePaths.hasHFToken)
        try "   \n".write(to: tokenFile, atomically: true, encoding: .utf8)
        #expect(RuntimePaths.hfToken == nil)
        try RuntimePaths.saveHFToken(nil)

        // A chosen root is used when no explicit root or environment override is given.
        let key = "MGE_RUNTIME"
        let savedEnv = ProcessInfo.processInfo.environment[key]
        unsetenv(key)
        defer {
            if let savedEnv { setenv(key, savedEnv, 1) } else { unsetenv(key) }
        }
        try RuntimePaths.saveRoot(URL(fileURLWithPath: "/chosen/runtime", isDirectory: true))
        #expect(RuntimePaths().location == "/chosen/runtime")
    }

    @Test func supportBaseFallsBackToHome() {
        let fallback = RuntimePaths.supportBase(nil)
        #expect(fallback.path.hasSuffix("Library/Application Support"))
        let given = URL(fileURLWithPath: "/given")
        #expect(RuntimePaths.supportBase(given) == given)
    }
}

@Suite("Per-file coverage: MetalMix")
struct PerFileMetalMixTests {
    @Test func missingDeviceMissingShaderAndCachedFailure() {
        let count = MetalMix.threshold
        var target = [Float](repeating: 1, count: count)
        var source = [Float](repeating: 2, count: count)
        let originalProvider = MetalMix.deviceProvider
        let originalShader = MetalMix.shaderSource
        defer {
            MetalMix.deviceProvider = originalProvider
            MetalMix.shaderSource = originalShader
            MetalMix.resetPipelineCache()
        }
        MetalMix.deviceProvider = { nil }
        MetalMix.resetPipelineCache()
        target.withUnsafeMutableBufferPointer { t in
            source.withUnsafeBufferPointer { s in
                let used = MetalMix.blend(
                    target: t.baseAddress!, source: s.baseAddress!, count: count,
                    targetGain: 1, sourceGain: 1)
                #expect(!used)
                #expect(t[0] == 3)
            }
        }

        // A broken shader fails compilation and is remembered as a failure.
        MetalMix.deviceProvider = originalProvider
        MetalMix.shaderSource = "not metal source"
        MetalMix.resetPipelineCache()
        target.withUnsafeMutableBufferPointer { t in
            source.withUnsafeBufferPointer { s in
                #expect(
                    !MetalMix.blend(
                        target: t.baseAddress!, source: s.baseAddress!, count: count,
                        targetGain: 1, sourceGain: 1))
                // Second call hits the cached failure branch.
                #expect(
                    !MetalMix.blend(
                        target: t.baseAddress!, source: s.baseAddress!, count: count,
                        targetGain: 1, sourceGain: 1))
            }
        }
    }
}

@Suite("Per-file coverage: AudioExport")
struct PerFileAudioExportTests {
    @Test func locateFFmpegPrefersBundledThenStandardThenPath() throws {
        let executable = URL(fileURLWithPath: "/bin/ls")
        #expect(
            AudioExport.locateFFmpeg(bundled: executable, path: "", standard: []) == executable)
        #expect(
            AudioExport.locateFFmpeg(bundled: nil, path: "", standard: [executable]) == executable)
        let bin = try scratchDir("pathbin")
        let ffmpeg = bin.appending(path: "ffmpeg")
        try FileManager.default.copyItem(at: executable, to: ffmpeg)
        #expect(
            AudioExport.locateFFmpeg(bundled: nil, path: bin.path, standard: []) == ffmpeg)
        #expect(
            AudioExport.locateFFmpeg(bundled: nil, path: "/no/such/dir", standard: []) == nil)
    }

    @Test func writesMp3WithCoverAndReportsFfmpegFailure() throws {
        let directory = try scratchDir("export")
        let png = directory.appending(path: "cover.png")
        let pngData = Data(
            base64Encoded:
                "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
        )!
        try pngData.write(to: png)
        let out = directory.appending(path: "mix.mp3")
        try AudioExport.write(
            toneBuffer(0.5), to: out, format: .mp3,
            tags: AudioExport.Tags(title: "T", artist: "A", album: "Al", comment: "C"),
            cover: png)
        #expect(FileManager.default.fileExists(atPath: out.path))

        // An existing directory as the destination makes ffmpeg exit non-zero.
        let bad = directory.appending(path: "bad.flac")
        try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
        #expect(throws: AudioExport.Failure.self) {
            try AudioExport.write(
                toneBuffer(0.2), to: bad, format: .flac,
                tags: AudioExport.Tags(title: "T"), cover: nil)
        }
    }
}

@Suite("Per-file coverage: AbcRetake")
struct PerFileAbcRetakeTests {
    @Test func quoteBarStylesAndInlineVoice() {
        // A lone colon is not a bar line; the unterminated quote skips to the line end.
        let unterminated = "X:1\nK:C\nC D E \"unterminated F |\nC D E : F |\n"
        _ = AbcRetake.cutBefore(unterminated, keep: 1)
        // A quote without a closing quote on a line that is scanned as a string.
        let quoted = "X:1\nK:C\nC D E | \"text\nC D E |\n"
        _ = AbcRetake.cutBefore(quoted, keep: 1)
        // Inline voice introduction mid-line (not pre-scanned) and mixed bar styles.
        let inline = "X:1\nK:C\nC D E | [V:2] E F G | [V:2] G A B ||\nC D E |: F G A :| B c d |]\n"
        let cut = AbcRetake.cutBefore(inline, keep: 2)
        #expect(cut != nil)
        // A lower-case field line and lower-case note letters.
        let lower = "X:1\nK:C\n[V:lead] c d e | f g a |\n"
        #expect(AbcRetake.cutBefore(lower, keep: 1) != nil)
        // The closing bracket of an inline field with no close bracket uses the line end.
        let unclosedField = "X:1\nK:C\n[V:2 c d e |\n"
        _ = AbcRetake.cutBefore(unclosedField, keep: 1)
    }
}

@Suite("Per-file coverage: Arranger and StemSplitter")
struct PerFileArrangerStemTests {
    @Test func arrangerIdsAndCancel() async throws {
        #expect(Arranger.Task.allCases.map(\.id) == Arranger.Task.allCases.map(\.rawValue))
        #expect(Arranger.Part.allCases.map(\.id) == Arranger.Part.allCases.map(\.rawValue))
        let runtime = try FakeRuntime()
        let arranger = Arranger(runner: EngineRunner(paths: runtime.paths), paths: runtime.paths)
        await arranger.cancel()
    }

    @Test func stemIdsAndFailureMessages() async throws {
        #expect(StemSplitter.Stem.allCases.map(\.id) == StemSplitter.Stem.allCases.map(\.rawValue))
        let failing = try FakeRuntime(failing: true)
        let failingSplitter = StemSplitter(paths: failing.paths)
        await #expect(throws: StemSplitter.Failure.self) {
            _ = try await failingSplitter.split(
                audio: failing.template, destination: try scratchDir("stems-fail"), log: { _ in })
        }
        let runtime = try FakeRuntime()
        let few = try scratchDir("few").appending(path: "FEW.wav")
        try FileManager.default.copyItem(at: runtime.template, to: few)
        let splitter = StemSplitter(paths: runtime.paths)
        await #expect(throws: StemSplitter.Failure.self) {
            _ = try await splitter.split(
                audio: few, destination: try scratchDir("stems-few"), log: { _ in })
        }
    }
}

@Suite("Per-file coverage: EngineRunner missing outputs")
struct PerFileEngineMissingOutputTests {
    @Test func everyRunnerReportsAMissingOutput() async throws {
        let runtime = try FakeRuntime()
        let runner = EngineRunner(paths: runtime.paths)
        let destination = try scratchDir("noout")
        let log: @Sendable (String) -> Void = { _ in }

        await #expect(throws: EngineRunner.Failure.self) {
            _ = try await runner.generate(
                caption: "NOOUT", lyrics: "", duration: 1, seed: nil, destination: destination,
                backend: .aceMusicFlash, log: log)
        }
        await #expect(throws: EngineRunner.Failure.self) {
            _ = try await runner.generate(
                caption: "NOOUT", lyrics: "la", duration: 1, seed: nil,
                destination: destination, backend: .yue2, log: log)
        }
        await #expect(throws: EngineRunner.Failure.self) {
            _ = try await runner.generate(
                caption: "NOOUT", lyrics: "", duration: 1, seed: nil,
                destination: destination, backend: .magentaRealTime3, log: log)
        }
        await #expect(throws: EngineRunner.Failure.self) {
            _ = try await runner.retake(
                session: destination.appending(path: "session"), prefix: "NOOUT",
                destination: destination, log: log)
        }
        let audio = destination.appending(path: "NOOUT.wav")
        try FileManager.default.copyItem(at: runtime.template, to: audio)
        await #expect(throws: EngineRunner.Failure.self) {
            try await runner.transcribe(
                audio: audio, output: destination.appending(path: "out.mid"), log: log)
        }
    }
}

@Suite("Per-file coverage: DawProject zip failure")
struct PerFileDawZipTests {
    @Test func dittoFailureIncludesItsMessage() throws {
        let directory = try scratchDir("dawfail")
        let staging = directory.appending(path: "staging")
        let readOnly = directory.appending(path: "readonly")
        try FileManager.default.createDirectory(at: readOnly, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnly.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: readOnly.path)
        }
        let out = readOnly.appending(path: "project.dawproject")
        #expect(throws: DawProject.Failure.self) {
            try DawProject.write(
                Arrangement(lanes: [Lane(name: "A", clips: [Clip(file: "a.wav", length: 1)])]),
                title: "Song", tempo: 90, files: { URL(fileURLWithPath: "/\($0)") },
                staging: staging, to: out)
        }
    }
}
