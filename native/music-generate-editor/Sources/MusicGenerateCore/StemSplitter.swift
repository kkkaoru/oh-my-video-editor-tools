import Foundation

/// Splits a finished song into the four stems a mix is built from, using Demucs.
public actor StemSplitter {
    public enum Stem: String, CaseIterable, Identifiable, Sendable {
        case vocals, drums, bass, other

        public var id: String { rawValue }
        public var label: String { rawValue.capitalized }
    }

    public struct Failure: Error, CustomStringConvertible {
        public let message: String
        public var description: String { message }
    }

    private let paths: RuntimePaths
    private var running: Process?

    public init(paths: RuntimePaths) {
        self.paths = paths
    }

    public var isAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: paths.python.path) && hasDemucs
    }

    /// Demucs is optional, so its absence is a clear message rather than a crash.
    private var hasDemucs: Bool {
        let versions =
            (try? FileManager.default.contentsOfDirectory(
                at: paths.runtimeRoot.appending(path: "venv/lib", directoryHint: .isDirectory),
                includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return versions.contains { version in
            let packages = version.appending(path: "site-packages", directoryHint: .isDirectory)
            return FileManager.default.fileExists(
                atPath: packages.appending(path: "demucs").path)
        }
    }

    public func cancel() {
        running?.terminate()
        running = nil
    }

    /// Writes `vocals.wav`, `drums.wav`, `bass.wav` and `other.wav` into `destination`.
    public func split(
        audio: URL,
        destination: URL,
        log: @escaping @Sendable (String) -> Void
    ) async throws -> [Stem: URL] {
        guard isAvailable else {
            throw Failure(message: "Demucs is not installed in this runtime")
        }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = paths.python
        process.arguments = [
            "-m", "demucs", "-n", "htdemucs", "--out", destination.path, audio.path,
        ]
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONUNBUFFERED"] = "1"
        environment["HF_HOME"] = paths.runtimeRoot.appending(path: "hf").path
        environment["TORCH_HOME"] = paths.runtimeRoot.appending(path: "hf/torch").path
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        running = process
        try process.run()
        for try await line in pipe.fileHandleForReading.bytes.lines { log(line) }
        process.waitUntilExit()
        running = nil
        guard process.terminationStatus == 0 else {
            throw Failure(message: "demucs exit status \(process.terminationStatus)")
        }

        // Demucs writes <out>/<model>/<track name>/<stem>.wav.
        let found = Self.stems(in: destination)
        guard found.count == Stem.allCases.count else {
            throw Failure(message: "demucs wrote \(found.count) of 4 stems")
        }
        return found
    }

    /// Walks the output directory, which cannot be done from the async context directly.
    public nonisolated static func stems(in destination: URL) -> [Stem: URL] {
        var found: [Stem: URL] = [:]
        let walker = FileManager.default.enumerator(
            at: destination, includingPropertiesForKeys: nil)
        while let url = walker?.nextObject() as? URL {
            guard url.pathExtension == "wav" else { continue }
            if let stem = Stem(rawValue: url.deletingPathExtension().lastPathComponent) {
                found[stem] = url
            }
        }
        return found
    }
}
