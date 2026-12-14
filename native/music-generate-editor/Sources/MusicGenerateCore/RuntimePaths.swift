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
        } else {
            self.runtimeRoot = URL(fileURLWithPath: Self.defaultRuntime, isDirectory: true)
        }
    }

    public var python: URL { runtimeRoot.appending(path: "venv/bin/python") }
    public var models: URL { runtimeRoot.appending(path: "models", directoryHint: .isDirectory) }
    public var languageModel: URL {
        models.appending(path: "lm-mlx-4bit", directoryHint: .isDirectory)
    }
    public var drafter: URL { models.appending(path: "drafter", directoryHint: .isDirectory) }
    public var dit: URL { models.appending(path: "dit", directoryHint: .isDirectory) }
    public var decoder: URL { models.appending(path: "decoder", directoryHint: .isDirectory) }
    /// MuScriptor's weights are gated on Hugging Face, so they appear here only once the
    /// license has been accepted and `backend/setup.sh` has fetched them.
    public var muscriptorWeights: URL { models.appending(path: "muscriptor/model.safetensors") }
    public var hasMuscriptor: Bool {
        FileManager.default.fileExists(atPath: muscriptorWeights.path)
    }

    /// A generation needs the interpreter plus the four model directories.
    public var missingPieces: [String] {
        var missing: [String] = []
        if !FileManager.default.isExecutableFile(atPath: python.path) { missing.append("venv") }
        for (name, url) in [("lm-mlx-4bit", languageModel), ("dit", dit), ("decoder", decoder)] {
            if !FileManager.default.fileExists(atPath: url.appending(path: "config.json").path) {
                missing.append("models/\(name)")
            }
        }
        return missing
    }

    /// The project library. Kept in the user's Music folder so the files are easy to back up.
    public static var library: URL {
        let base =
            FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Music")
        return base.appending(path: "MusicGenerateEditor", directoryHint: .isDirectory)
    }
}
