import Foundation

/// How a song is filed: favourites, tags, collections, and the 30-day trash.
public struct LibraryMetadata: Codable, Hashable, Sendable {
    public var favourite: Bool
    public var tags: [String]
    public var collections: [String]
    /// Set when the song is put in the trash; it is purged 30 days later.
    public var trashedAt: Date?
    /// Play count, so the library can sort by what is actually used.
    public var plays: Int

    public init(
        favourite: Bool = false,
        tags: [String] = [],
        collections: [String] = [],
        trashedAt: Date? = nil,
        plays: Int = 0
    ) {
        self.favourite = favourite
        self.tags = tags
        self.collections = collections
        self.trashedAt = trashedAt
        self.plays = plays
    }

    /// Songs leave the trash by themselves after this long.
    public static let trashDays = 30

    public var isTrashed: Bool { trashedAt != nil }

    public func purgeDate(calendar: Calendar = .current) -> Date? {
        trashedAt.flatMap { calendar.date(byAdding: .day, value: Self.trashDays, to: $0) }
    }

    private enum CodingKeys: String, CodingKey {
        case favourite, tags, collections, trashedAt, plays
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        favourite = try values.decodeIfPresent(Bool.self, forKey: .favourite) ?? false
        tags = try values.decodeIfPresent([String].self, forKey: .tags) ?? []
        collections = try values.decodeIfPresent([String].self, forKey: .collections) ?? []
        trashedAt = try values.decodeIfPresent(Date.self, forKey: .trashedAt)
        plays = try values.decodeIfPresent(Int.self, forKey: .plays) ?? 0
    }
}

/// The library filters the sidebar offers.
public enum LibraryFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case favourites
    case today
    case made
    case hasStems
    case hasNotes
    case trash

    public var id: String { rawValue }

    public var label: String {
        Loc.t(rawLabel)
    }

    private var rawLabel: String {
        switch self {
        case .all: "All songs"
        case .favourites: "Favourites"
        case .today: "Today"
        case .made: "Generated"
        case .hasStems: "With stems"
        case .hasNotes: "With notes"
        case .trash: "Trash"
        }
    }

    public var symbol: String {
        switch self {
        case .all: "music.note.list"
        case .favourites: "star.fill"
        case .today: "calendar"
        case .made: "sparkles"
        case .hasStems: "square.stack.3d.up"
        case .hasNotes: "music.quarternote.3"
        case .trash: "trash"
        }
    }
}

/// How the library is ordered.
public enum LibrarySort: String, CaseIterable, Identifiable, Sendable {
    case newest
    case oldest
    case played

    public var id: String { rawValue }

    public var label: String {
        Loc.t(rawLabel)
    }

    private var rawLabel: String {
        switch self {
        case .newest: "Newest first"
        case .oldest: "Oldest first"
        case .played: "Most played"
        }
    }
}

/// A day range the library can be narrowed to, the way remiqora's date presets work.
public enum LibraryDatePreset: String, CaseIterable, Identifiable, Sendable {
    case today
    case week
    case month
    case all

    public var id: String { rawValue }

    public var label: String {
        let key =
            switch self {
            case .today: "Today"
            case .week: "Last 7 days"
            case .month: "Last 30 days"
            case .all: "Any date"
            }
        return Loc.t(key)
    }

    /// The first and last day the preset covers, or nil for "any date".
    public func days(now: Date = Date(), calendar: Calendar = .current) -> (from: Date, to: Date)? {
        let count =
            switch self {
            case .today: 0
            case .week: 6
            case .month: 29
            case .all: -1
            }
        guard count >= 0 else { return nil }
        let today = calendar.startOfDay(for: now)
        guard let from = calendar.date(byAdding: .day, value: -count, to: today) else { return nil }
        return (from, today)
    }
}

/// Searching and filtering the library, kept apart from the views so it can be tested.
public enum LibraryQuery {
    /// One page of a list, with the page clamped to what exists, so a shrinking list never
    /// leaves the reader on an empty page.
    public static func page<T>(_ items: [T], page: Int, size: Int) -> [T] {
        guard size > 0, !items.isEmpty else { return [] }
        let pages = (items.count + size - 1) / size
        let index = min(max(0, page), pages - 1)
        return Array(items.dropFirst(index * size).prefix(size))
    }

    public static func pageCount(_ count: Int, size: Int) -> Int {
        guard size > 0 else { return 1 }
        return max(1, (count + size - 1) / size)
    }

    /// Songs matching the filter, the search text and the collection, newest first.
    public static func apply(
        _ projects: [Project],
        filter: LibraryFilter = .all,
        search: String = "",
        collection: String? = nil,
        tag: String? = nil,
        sort: LibrarySort = .newest,
        from: Date? = nil,
        to: Date? = nil,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [Project] {
        // Both bounds are whole days: the last day is included up to its end, which is the
        // midnight after it.
        let firstDay = from.map { calendar.startOfDay(for: $0) }
        let dayAfterLast = to.flatMap {
            calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: $0))
        }
        let words =
            search.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(separator: " ")
            .map(String.init)
        return projects.filter { project in
            switch filter {
            case .all: if project.library.isTrashed { return false }
            case .favourites:
                if project.library.isTrashed || !project.library.favourite { return false }
            case .today:
                if project.library.isTrashed { return false }
                if !calendar.isDate(project.modifiedAt, inSameDayAs: now) { return false }
            case .made:
                if project.library.isTrashed { return false }
                if project.takes.isEmpty { return false }
            case .hasStems:
                if project.library.isTrashed { return false }
                if project.arrangement.lanes.count < 2 { return false }
            case .hasNotes:
                if project.library.isTrashed { return false }
                if project.score.tracks.allSatisfy({ $0.notes.isEmpty }) { return false }
            case .trash: if !project.library.isTrashed { return false }
            }
            if let firstDay, project.createdAt < firstDay { return false }
            if let dayAfterLast, project.createdAt >= dayAfterLast { return false }
            if let collection, !project.library.collections.contains(collection) { return false }
            if let tag, !project.library.tags.contains(tag) { return false }
            guard !words.isEmpty else { return true }
            let haystack =
                "\(project.title) \(project.prompt) \(project.library.tags.joined(separator: " "))"
                .lowercased()
            return words.allSatisfy { haystack.contains($0) }
        }
        .sorted { left, right in
            switch sort {
            case .newest: left.modifiedAt > right.modifiedAt
            case .oldest: left.modifiedAt < right.modifiedAt
            case .played: left.library.plays > right.library.plays
            }
        }
    }

    /// Every collection named by a song, alphabetically.
    public static func collections(in projects: [Project]) -> [String] {
        Set(projects.flatMap(\.library.collections)).sorted()
    }

    public static func tags(in projects: [Project]) -> [String] {
        Set(projects.flatMap(\.library.tags)).sorted()
    }

    /// Songs whose 30 days in the trash are up.
    public static func expired(_ projects: [Project], now: Date = Date()) -> [Project] {
        projects.filter { project in
            guard let purge = project.library.purgeDate() else { return false }
            return purge <= now
        }
    }
}
