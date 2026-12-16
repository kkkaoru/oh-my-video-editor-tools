import Foundation

/// A generation engine the app can drive. Each is a separate local program with its own
/// weights, so what can run is probed on disk instead of assumed.
public enum GenerationBackend: String, Codable, CaseIterable, Identifiable, Sendable {
    case aceMusicFlash
    case aceStep
    case yue2
    case stableAudio3
    case magentaRealTime
    case magentaRealTime3

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .aceMusicFlash: Loc.t("ACE Music V1 Flash")
        case .aceStep: Loc.t("ACE-Step 1.5")
        case .yue2: Loc.t("YuE2-3B")
        case .stableAudio3: Loc.t("Stable Audio 3")
        case .magentaRealTime: Loc.t("Magenta RealTime 2")
        case .magentaRealTime3: Loc.t("Magenta RealTime 3")
        }
    }

    public var detail: String {
        switch self {
        case .aceMusicFlash: "Songs with vocals up to 10 minutes, or a score it sings"
        case .aceStep: "Fast generation, covers and section repainting"
        case .yue2: "Full-length songs that plan their score first"
        case .stableAudio3: "Instrumentals and sound effects from a description"
        case .magentaRealTime: "Fast instrumental sketches and continuations"
        case .magentaRealTime3: "Audio to audio: adds a role or continues a recording"
        }
    }

    /// The Python module and the model files the backend needs, under the runtime root.
    /// Each model is a folder and the file inside it that proves the weights are there.
    var requirements: (module: String, models: [(name: String, marker: String)]) {
        switch self {
        case .aceMusicFlash:
            ("acemusic", [
                ("lm-mlx-4bit", "config.json"), ("dit", "config.json"),
                ("decoder", "config.json"),
            ])
        case .aceStep: ("acestep", [("acestep", "config.json")])
        case .yue2:
            ("yue2", [("YuE2-3B", "config.json"), ("YuE2-Vae", "config.json")])
        case .stableAudio3: ("stable_audio_tools", [("stable-audio-3", "config.json")])
        case .magentaRealTime:
            ("magenta_rt", Self.magentaModels + [("mrt2_base", "mrt2_base.mlxfn")])
        case .magentaRealTime3:
            ("magenta_rt", Self.magentaModels + [("mrt3_base", "mrt3_base.mlxfn")])
        }
    }

    /// Shared Magenta RealTime resources, stored under `models/magenta-rt-v3`.
    private static let magentaModels: [(name: String, marker: String)] = [
        ("resources/musiccoca", "text_encoder.tflite"),
        ("resources/spectrostream", "decoder.safetensors"),
    ]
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
