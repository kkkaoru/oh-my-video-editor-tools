import Foundation

/// Where the Python inference runtime, its models and the project library live.
///
/// The runtime root is outside the boot volume by default: the weights are ~10 GB and this
/// Mac keeps the boot volume near its free-space floor.
public struct RuntimePaths: Sendable {
    public static let defaultRuntime = "/Volumes/m.2-ssd/movie/replay-work/music-generate-editor"

    public let runtimeRoot: URL

    public init(runtimeRoot: URL? = nil) {
        if let runtimeRoot {
            self.runtimeRoot = runtimeRoot
        } else if let override = ProcessInfo.processInfo.environment["MGE_RUNTIME"] {
            self.runtimeRoot = URL(fileURLWithPath: override, isDirectory: true)
        } else if let chosen = Self.savedRoot {
            self.runtimeRoot = chosen
        } else {
            self.runtimeRoot = URL(fileURLWithPath: Self.defaultRuntime, isDirectory: true)
        }
    }

    /// The folder the user picked, when they did.
    ///
    /// macOS asks before an app touches a removable volume and does not always keep the answer,
    /// so the runtime is not assumed to sit at one fixed place: the chosen folder is remembered
    /// here and a missing runtime is reported as such instead of as a broken engine.
    public static var savedRoot: URL? {
        guard let text = try? String(contentsOf: overrideFile, encoding: .utf8) else { return nil }
        let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Remembers `url` for the next launch; `nil` goes back to the default location.
    public static func saveRoot(_ url: URL?) throws {
        let folder = overrideFile.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try (url?.path ?? "").write(to: overrideFile, atomically: true, encoding: .utf8)
    }

    /// The Hugging Face token, when the user saved one.
    ///
    /// Some weights (MuScriptor's, for one) sit behind a gated repository, so the download needs
    /// the user's own token. It is read from a file only this account can read and handed to the
    /// engine as `HF_TOKEN`; it is never logged or shown.
    public static var hfToken: String? {
        guard let text = try? String(contentsOf: tokenFile, encoding: .utf8) else { return nil }
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    public static var hasHFToken: Bool { hfToken != nil }

    /// Saves `token`, or forgets it when nil.
    public static func saveHFToken(_ token: String?) throws {
        let trimmed = (token ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            try? FileManager.default.removeItem(at: tokenFile)
            return
        }
        try FileManager.default.createDirectory(
            at: tokenFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try trimmed.write(to: tokenFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: tokenFile.path)
    }

    private static var tokenFile: URL {
        overrideFile.deletingLastPathComponent().appending(path: "hf-token.txt")
    }

    /// Test seam: redirects the per-user support files so tests never touch the real ones.
    nonisolated(unsafe) static var supportDirectoryOverride: URL?

    static func supportBase(_ first: URL?) -> URL {
        first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appending(
                path: "Library/Application Support")
    }

    private static var overrideFile: URL {
        let base =
            supportDirectoryOverride
            ?? supportBase(
                FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
                    .first)
        return base.appending(path: "MusicGenerateEditor/runtime-path.txt")
    }

    /// True when the interpreter is there: the one file a generation cannot start without.
    ///
    /// Reading it is what makes macOS ask for removable-volume permission, so nothing calls this
    /// until the user asks to check or starts a generation.
    public var isReachable: Bool {
        FileManager.default.isExecutableFile(atPath: python.path)
    }

    /// Where the runtime is, as text only: showing it must not touch the volume.
    public var location: String { runtimeRoot.path }

    public var python: URL { runtimeRoot.appending(path: "venv/bin/python") }
    public var models: URL { runtimeRoot.appending(path: "models", directoryHint: .isDirectory) }
    public var languageModel: URL {
        models.appending(path: "lm-mlx-4bit", directoryHint: .isDirectory)
    }
    /// The MLX language model is one folder per width, so the width a run asks for must be one of
    /// these; the engine picks the folder by `--bits` and fails when it is absent.
    public var installedLanguageModelWidths: [Int] {
        [4, 8, 16].filter { width in
            FileManager.default.fileExists(
                atPath: models.appending(path: "lm-mlx-\(width)bit")
                    .appending(path: "config.json").path)
        }
    }
    public var drafter: URL { models.appending(path: "drafter", directoryHint: .isDirectory) }
    public var dit: URL { models.appending(path: "dit", directoryHint: .isDirectory) }
    public var decoder: URL { models.appending(path: "decoder", directoryHint: .isDirectory) }
    /// YuE2-3B's weights and its VAE, as the `yue2` package expects them.
    public var yue2Model: URL {
        models.appending(path: "YuE2-3B", directoryHint: .isDirectory)
    }
    public var yue2Vae: URL {
        models.appending(path: "YuE2-Vae", directoryHint: .isDirectory)
    }
    /// Magenta RealTime's home: `MAGENTA_HOME` points here and the package keeps
    /// `magenta-rt-v3/{models,resources,checkpoints,outputs}` under it.
    public var magentaHome: URL { models }
    public var magentaRoot: URL {
        models.appending(path: "magenta-rt-v3", directoryHint: .isDirectory)
    }
    /// MuScriptor's own weights, if they were fetched; otherwise the engine downloads its default
    /// `medium` checkpoint on first use.
    public var muscriptorWeights: URL { models.appending(path: "muscriptor/model.safetensors") }
    public var hasMuscriptorWeights: Bool {
        FileManager.default.fileExists(atPath: muscriptorWeights.path)
    }
    /// Transcription is available when the package imports, the same rule the engines follow: the
    /// interpreter is what will run it, and a weights folder says nothing about that.
    public var hasMuscriptor: Bool { hasModule("muscriptor") }

    /// A generation needs the interpreter plus the model directories the chosen backend reads.
    public var missingPieces: [String] { status(of: .aceMusicFlash).missing }

    /// What one engine needs and does not have yet.
    public func status(of backend: GenerationBackend) -> BackendStatus {
        var missing: [String] = []
        if !FileManager.default.isExecutableFile(atPath: python.path) { missing.append("venv") }
        let requirements = backend.requirements
        if !hasModule(requirements.module) { missing.append("\(requirements.module) package") }
        for model in requirements.models {
            let marker =
                backend == .magentaRealTime || backend == .magentaRealTime3
                ? magentaRoot.appending(path: model.name).appending(path: model.marker)
                : models.appending(path: model.name, directoryHint: .isDirectory)
                    .appending(path: model.marker)
            if !FileManager.default.fileExists(atPath: marker.path) {
                missing.append("models/\(model.name)")
            }
        }
        return BackendStatus(backend: backend, missing: missing)
    }

    public var backendStatuses: [BackendStatus] { GenerationBackend.allCases.map(status(of:)) }

    /// True when `module` imports from the venv.
    ///
    /// Listing `site-packages` is enough in a terminal but comes back empty in the app bundle,
    /// where the volume holding the venv needs a permission the listing does not get. The
    /// interpreter is the authority: it is what will run the engine, and a module it cannot
    /// import cannot be generated with either.
    private func hasModule(_ module: String) -> Bool {
        if Self.listedModule(module, runtimeRoot: runtimeRoot) { return true }
        let key = "\(python.path)|\(module)"
        Self.probeLock.lock()
        if let known = Self.moduleProbes[key] {
            Self.probeLock.unlock()
            return known
        }
        Self.probeLock.unlock()
        let found = Self.imports(module, python: python)
        Self.probeLock.lock()
        Self.moduleProbes[key] = found
        Self.probeLock.unlock()
        return found
    }

    private static let probeLock = NSLock()
    nonisolated(unsafe) private static var moduleProbes: [String: Bool] = [:]

    /// The package sitting in `site-packages`, by name or as an editable install.
    private static func listedModule(_ module: String, runtimeRoot: URL) -> Bool {
        let versions =
            (try? FileManager.default.contentsOfDirectory(
                at: runtimeRoot.appending(path: "venv/lib", directoryHint: .isDirectory),
                includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        for version in versions {
            let packages = version.appending(path: "site-packages", directoryHint: .isDirectory)
            let entries =
                (try? FileManager.default.contentsOfDirectory(
                    at: packages, includingPropertiesForKeys: nil, options: [])) ?? []
            for entry in entries {
                let name = entry.lastPathComponent
                if name == module || name.hasPrefix("\(module)-")
                    || (name.hasPrefix("__editable__") && name.contains(module))
                {
                    return true
                }
            }
        }
        return false
    }

    /// Asks the venv interpreter whether the module resolves. `find_spec` does not import it,
    /// so this stays fast even for a package that pulls in torch.
    private static func imports(_ module: String, python: URL) -> Bool {
        guard FileManager.default.isExecutableFile(atPath: python.path) else { return false }
        let process = Process()
        process.executableURL = python
        process.arguments = [
            "-c", "import importlib.util as u, sys; sys.exit(0 if u.find_spec(sys.argv[1]) else 3)",
            module,
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return false
        }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// The project library. Kept in the user's Music folder so the files are easy to back up.
    public static var library: URL {
        let base =
            FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Music")
        return base.appending(path: "MusicGenerateEditor", directoryHint: .isDirectory)
    }
}
