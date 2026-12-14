import Foundation
import Testing

@testable import TranscriptCore

/// The songs MusicGenerateEditor saved are offered as BGM, newest first, and one without a
/// rendered `audio.wav` is reported rather than listed.
struct MusicGenerateLibraryTests {
    private func song(
        _ root: URL, folder: String, title: String, created: String, audio: Bool
    ) throws {
        let directory = root.appending(path: folder, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let json = """
            {"id":"00000000-0000-0000-0000-000000000000","title":"\(title)",
             "createdAt":"\(created)","modifiedAt":"\(created)",
             "settings":{"source":"text","loop":true,"segments":1,"placement":"replace",
                         "repeatToSource":false,"crossfade":0.03}}
            """
        try Data(json.utf8).write(to: directory.appending(path: "project.json"))
        if audio {
            try Data([0x52, 0x49, 0x46, 0x46]).write(to: directory.appending(path: "audio.wav"))
        }
    }

    @Test func listsRenderedSongsNewestFirst() throws {
        let root = URL(filePath: NSTemporaryDirectory())
            .appending(path: "mge-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try song(
            root, folder: "AAAAAAAA", title: "Older", created: "2026-12-01T00:00:00Z", audio: true)
        try song(
            root, folder: "BBBBBBBB", title: "Newer", created: "2026-12-14T00:00:00Z", audio: true)
        try song(
            root, folder: "CCCCCCCC", title: "Unfinished", created: "2026-12-15T00:00:00Z",
            audio: false)

        let (tracks, issues) = MusicGenerateLibrary.load(in: root)

        #expect(tracks.map(\.title) == ["Newer", "Older"])
        #expect(tracks.allSatisfy { $0.id.hasPrefix(MusicGenerateLibrary.idPrefix) })
        #expect(tracks.allSatisfy { $0.loops })
        #expect(tracks.allSatisfy { $0.audioURL.lastPathComponent == "audio.wav" })
        #expect(issues == ["CCCCCCCC"])
    }

    @Test func aSongIsSearchableByTitle() throws {
        let root = URL(filePath: NSTemporaryDirectory())
            .appending(path: "mge-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try song(
            root, folder: "DDDDDDDD", title: "Blue Hour", created: "2026-12-14T00:00:00Z",
            audio: true)

        let (tracks, _) = MusicGenerateLibrary.load(in: root)

        #expect(BGMLibrary.search(tracks, query: "blue").count == 1)
        #expect(BGMLibrary.search(tracks, query: "green").isEmpty)
    }
}
