import Foundation

/// A folder of recordings meant for training a LoRA, plus the words that should call it back.
///
/// The app only gathers and records the set: training itself runs in ACE-Step's own trainer, which
/// has to be installed in the runtime folder first. Keeping the manifest separate from the engine
/// means a set gathered today is still there when the trainer arrives.
public struct LoraDataset: Codable, Identifiable, Sendable, Equatable {
    public var id: UUID
    public var name: String
    /// The word put in a prompt to ask for this sound.
    public var trigger: String
    /// File names inside the set's own folder.
    public var files: [String]
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        trigger: String,
        files: [String] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.trigger = trigger
        self.files = files
        self.createdAt = createdAt
    }

    public var folderName: String { id.uuidString.prefix(8).description }
}

public struct LoraStore: Sendable {
    public let root: URL

    public init(
        root: URL = RuntimePaths.library.appending(path: "lora", directoryHint: .isDirectory)
    ) {
        self.root = root
    }

    public func folder(for dataset: LoraDataset) -> URL {
        root.appending(path: dataset.folderName, directoryHint: .isDirectory)
    }

    public func list() -> [LoraDataset] {
        let urls =
            (try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { url in
            guard let data = try? Data(contentsOf: url.appending(path: "dataset.json")) else {
                return nil
            }
            return try? JSONDecoder().decode(LoraDataset.self, from: data)
        }
        .sorted { $0.createdAt > $1.createdAt }
    }

    public func save(_ dataset: LoraDataset) throws {
        let folder = folder(for: dataset)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(dataset).write(to: folder.appending(path: "dataset.json"))
    }

    /// Copies a recording in and returns its name inside the set, or nil when it cannot be read.
    public func add(_ source: URL, to dataset: LoraDataset) throws -> String {
        let folder = folder(for: dataset)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = "\(UUID().uuidString.prefix(8))-\(source.lastPathComponent)"
        try FileManager.default.copyItem(at: source, to: folder.appending(path: name))
        return name
    }

    public func delete(_ dataset: LoraDataset) throws {
        try FileManager.default.removeItem(at: folder(for: dataset))
    }
}
