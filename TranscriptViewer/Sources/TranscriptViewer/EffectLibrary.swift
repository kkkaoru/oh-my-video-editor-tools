import Foundation

/// One saved effect preset in the Effects Library.
struct EffectLibraryPreset: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    var effect: ClipEffect

    init(id: UUID = UUID(), name: String, effect: ClipEffect) {
        self.id = id
        self.name = name
        self.effect = effect
    }
}

/// The Effects Library: named presets that can be inserted into any clipping group.
struct EffectLibrary: Codable, Equatable, Sendable {
    var version: Int = 1
    var name: String
    var presets: [EffectLibraryPreset]

    init(name: String = "エフェクトライブラリ", presets: [EffectLibraryPreset] = []) {
        self.name = name
        self.presets = presets
    }
}

enum EffectLibraryStore {
    static func url() -> URL? {
        if let checkout = BGMLibraryModel.checkout {
            return checkout.appending(path: "edits/effects-library.json")
        }
        var folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        for _ in 0..<6 {
            let edits = folder.appending(path: "edits")
            if FileManager.default.fileExists(atPath: edits.path(percentEncoded: false)) {
                return edits.appending(path: "effects-library.json")
            }
            folder = folder.deletingLastPathComponent()
        }
        return nil
    }

    static func load(from url: URL? = EffectLibraryStore.url()) -> EffectLibrary {
        guard let url, let data = try? Data(contentsOf: url),
            let library = try? JSONDecoder().decode(EffectLibrary.self, from: data)
        else { return EffectLibrary() }
        return library
    }

    static func save(_ library: EffectLibrary, to url: URL? = EffectLibraryStore.url()) throws {
        guard let url else { return }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(library).write(to: url, options: .atomic)
    }
}
