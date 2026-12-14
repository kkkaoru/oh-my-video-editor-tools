import Foundation

/// Songs made by the MusicGenerateEditor app, offered as BGM beside the downloaded library.
///
/// The app keeps one folder per song under `~/Music/MusicGenerateEditor/<short id>/` holding
/// `project.json` and the rendered `audio.wav`. Reading them here means a generated song can be
/// chosen as BGM without exporting or copying it first.
public enum MusicGenerateLibrary {
    public static let folderName = "MusicGenerateEditor"
    /// Prefix that keeps these ids apart from downloaded tracks in one list.
    public static let idPrefix = "music-generate-"

    private struct Project: Decodable {
        struct Settings: Decodable {
            let loop: Bool?
        }

        let title: String
        let createdAt: Date?
        let settings: Settings?
    }

    /// `~/Music/MusicGenerateEditor`, or nil when the app has never saved a song.
    public static func root(fileManager: FileManager = .default) -> URL? {
        let music =
            fileManager.urls(for: .musicDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appending(path: "Music")
        let root = music.appending(path: folderName, directoryHint: .isDirectory)
        var isDirectory: ObjCBool = false
        guard
            fileManager.fileExists(
                atPath: root.path(percentEncoded: false), isDirectory: &isDirectory),
            isDirectory.boolValue
        else { return nil }
        return root
    }

    /// Rendered songs, newest first, plus one issue per unreadable folder.
    public static func load(in root: URL, fileManager: FileManager = .default)
        -> (tracks: [BGMTrack], issues: [String])
    {
        guard
            let folders = try? fileManager.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return ([], [root.path(percentEncoded: false)]) }
        var tracks: [(BGMTrack, Date)] = []
        var issues: [String] = []
        for folder in folders {
            guard let track = track(in: folder, fileManager: fileManager) else {
                issues.append(folder.lastPathComponent)
                continue
            }
            tracks.append(track)
        }
        return (tracks.sorted { $0.1 > $1.1 }.map(\.0), issues)
    }

    /// One song, or nil while it has no rendered audio (still generating, or generation failed).
    private static func track(in folder: URL, fileManager: FileManager) -> (BGMTrack, Date)? {
        let audio = folder.appending(path: "audio.wav")
        let decoder = JSONDecoder()
        // The app writes ISO-8601 dates (`ProjectStore`).
        decoder.dateDecodingStrategy = .iso8601
        guard
            let values = try? audio.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]
            ),
            values.isRegularFile == true, values.isSymbolicLink != true,
            let data = try? Data(contentsOf: folder.appending(path: "project.json")),
            data.count <= 4 << 20,
            let project = try? decoder.decode(Project.self, from: data)
        else { return nil }
        let title = project.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let track = BGMTrack(
            id: idPrefix + folder.lastPathComponent,
            title: title.isEmpty ? folder.lastPathComponent : title,
            channel: folderName,
            channelURL: nil,
            pageURL: audio,
            audioURL: audio,
            thumbnailURL: audio,
            duration: nil,
            loops: project.settings?.loop ?? false,
            loudness: nil,
            timed: false
        )
        return (track, project.createdAt ?? .distantPast)
    }
}
