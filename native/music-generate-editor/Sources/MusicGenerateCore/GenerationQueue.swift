import Foundation

/// A generation waiting its turn.
///
/// Only one engine can hold the GPU, so a second request cannot start while the first runs.
/// Instead of refusing it, the request is written to disk here and started when the engine is
/// free — which also means a queue survives quitting the app.
public struct QueuedJob: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    /// The song the job writes into; its settings are read when the job starts.
    public var projectID: UUID
    public var title: String
    public var queuedAt: Date

    public init(id: UUID = UUID(), projectID: UUID, title: String, queuedAt: Date = Date()) {
        self.id = id
        self.projectID = projectID
        self.title = title
        self.queuedAt = queuedAt
    }
}

/// The queue file: an ordered list of jobs, oldest first.
public struct GenerationQueue: Codable, Hashable, Sendable {
    public var jobs: [QueuedJob]

    public init(jobs: [QueuedJob] = []) {
        self.jobs = jobs
    }

    public var isEmpty: Bool { jobs.isEmpty }
    public var next: QueuedJob? { jobs.first }

    /// Adds a job unless that song already has one waiting, so pressing Generate twice does not
    /// queue the same song twice.
    public mutating func add(_ job: QueuedJob) {
        guard !jobs.contains(where: { $0.projectID == job.projectID }) else { return }
        jobs.append(job)
    }

    public mutating func remove(_ id: UUID) {
        jobs.removeAll { $0.id == id }
    }

    public mutating func removeJobs(for projectID: UUID) {
        jobs.removeAll { $0.projectID == projectID }
    }

    // MARK: Storage

    /// Where the queue lives: beside the library, so every song shares one queue.
    public static var defaultURL: URL {
        RuntimePaths.library.appending(path: "generation-queue.json")
    }

    public static func load(from url: URL = defaultURL) -> GenerationQueue {
        guard let data = try? Data(contentsOf: url),
            let queue = try? JSONDecoder().decode(GenerationQueue.self, from: data)
        else { return GenerationQueue() }
        return queue
    }

    public func save(to url: URL = defaultURL) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Written through a sibling so a crash mid-write cannot leave half a queue behind.
        let temporary = url.appending(path: "\(UUID().uuidString).tmp")
        guard (try? data.write(to: temporary)) != nil else { return }
        _ = try? FileManager.default.replaceItemAt(url, withItemAt: temporary)
    }
}
