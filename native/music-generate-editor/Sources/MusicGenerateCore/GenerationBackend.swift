import Foundation

/// A generation engine the app can drive. Each is a separate local program with its own
/// weights, so what can run is probed on disk instead of assumed.
public enum GenerationBackend: String, Codable, CaseIterable, Identifiable, Sendable {
    case aceMusicFlash
    case aceStep
    case yue2
    case stableAudio3

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .aceMusicFlash: Loc.t("ACE Music V1 Flash")
        case .aceStep: Loc.t("ACE-Step 1.5")
        case .yue2: Loc.t("YuE2-3B")
        case .stableAudio3: Loc.t("Stable Audio 3")
        }
    }

    public var detail: String {
        switch self {
        case .aceMusicFlash: "Songs with vocals up to 10 minutes, or a score it sings"
        case .aceStep: "Fast generation, covers and section repainting"
        case .yue2: "Full-length songs that plan their score first"
        case .stableAudio3: "Instrumentals and sound effects from a description"
        }
    }

    /// The Python module and the model folders the backend needs, under the runtime root.
    var requirements: (module: String, models: [String]) {
        switch self {
        case .aceMusicFlash: ("acemusic", ["lm-mlx-4bit", "dit", "decoder"])
        case .aceStep: ("acestep", ["acestep"])
        case .yue2: ("yue", ["yue2-3b"])
        case .stableAudio3: ("stable_audio_tools", ["stable-audio-3"])
        }
    }
}

/// Whether one backend can run here, and what it is missing when it cannot.
public struct BackendStatus: Sendable, Hashable, Identifiable {
    public let backend: GenerationBackend
    /// Empty when the backend can run.
    public let missing: [String]

    public init(backend: GenerationBackend, missing: [String]) {
        self.backend = backend
        self.missing = missing
    }

    public var id: GenerationBackend { backend }
    public var isAvailable: Bool { missing.isEmpty }

    public var summary: String {
        isAvailable ? "Ready" : "Not installed: \(missing.joined(separator: ", "))"
    }
}
