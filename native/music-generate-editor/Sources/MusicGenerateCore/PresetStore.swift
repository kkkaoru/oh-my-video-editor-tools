import Foundation

/// A named set of generation settings, so a sound that worked can be called back later.
public struct GenerationPreset: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var settings: GenerationSettings
    public var createdAt: Date

    public init(
        id: UUID = UUID(), name: String, settings: GenerationSettings, createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.settings = settings
        self.createdAt = createdAt
    }
}

/// The presets file: one list shared by every song.
public struct PresetStore: Codable, Sendable {
    public var presets: [GenerationPreset]

    public init(presets: [GenerationPreset] = []) {
        self.presets = presets
    }

    public static var defaultURL: URL {
        RuntimePaths.library.appending(path: "generation-presets.json")
    }

    public static func load(from url: URL = defaultURL) -> PresetStore {
        guard let data = try? Data(contentsOf: url),
            let store = try? JSONDecoder().decode(PresetStore.self, from: data)
        else { return PresetStore() }
        return store
    }

    public func save(to url: URL = defaultURL) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// Saves under a name, replacing a preset that already has it rather than piling up twins.
    public mutating func put(name: String, settings: GenerationSettings) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if let index = presets.firstIndex(where: { $0.name == clean }) {
            presets[index].settings = settings
        } else {
            presets.append(GenerationPreset(name: clean, settings: settings))
        }
    }

    public mutating func remove(_ id: UUID) {
        presets.removeAll { $0.id == id }
    }
}
