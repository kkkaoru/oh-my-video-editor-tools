import Foundation

/// One project bundle on disk: `project.json`, the generated audio and the MIDI file.
///
/// The JSON is the source of truth for the edit state, so a project reopens with its notes,
/// tempo and track layout exactly as they were left.
public struct ProjectStore: Sendable {
    public let root: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(root: URL = RuntimePaths.library) {
        self.root = root
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
    }

    public func bundleURL(for id: UUID) -> URL {
        root.appending(path: String(id.uuidString.prefix(8)), directoryHint: .isDirectory)
    }

    /// Every saved project, newest first. A bundle without readable JSON is skipped.
    public func list() -> [Project] {
        let manager = FileManager.default
        guard
            let children = try? manager.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            )
        else { return [] }
        return children.compactMap { url in
            guard let data = try? Data(contentsOf: url.appending(path: "project.json")) else {
                return nil
            }
            return try? decoder.decode(Project.self, from: data)
        }
        .sorted { $0.modifiedAt > $1.modifiedAt }
    }

    /// Writes the project atomically, creating its bundle on first save.
    @discardableResult
    public func save(_ project: Project) throws -> URL {
        let bundle = bundleURL(for: project.id)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        var stamped = project
        stamped.modifiedAt = Date()
        let data = try encoder.encode(stamped)
        try data.write(to: bundle.appending(path: "project.json"), options: .atomic)
        return bundle
    }

    public func delete(_ project: Project) throws {
        let bundle = bundleURL(for: project.id)
        guard bundle.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try FileManager.default.removeItem(at: bundle)
    }

    public func audioURL(for project: Project) -> URL? {
        guard let name = project.audioFile else { return nil }
        return bundleURL(for: project.id).appending(path: name)
    }

    public func midiURL(for project: Project) -> URL {
        bundleURL(for: project.id).appending(path: "score.mid")
    }

    public func writeMIDI(_ project: Project) throws -> URL {
        let url = midiURL(for: project)
        try FileManager.default.createDirectory(
            at: bundleURL(for: project.id), withIntermediateDirectories: true)
        try MidiFile.encode(project.score).write(to: url, options: .atomic)
        return url
    }

    public func loadMIDI(_ url: URL) throws -> Score {
        try MidiFile.decode(Data(contentsOf: url))
    }
}
