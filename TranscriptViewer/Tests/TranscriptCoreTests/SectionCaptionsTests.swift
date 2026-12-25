import Foundation
import Testing

@testable import TranscriptCore
@testable import TranscriptViewer

/// Each cut section's captions switch, and the transition seconds typed in the panel: saved with
/// the group, so the viewer and the export hide them the same way next time (user, 2026-12-18).
@MainActor
struct SectionCaptionsTests {
    struct Fixture {
        let root: URL
        let movie: URL

        @MainActor
        init() throws {
            root = try transcriptTestWorkRoot().appending(
                path: "section-captions-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            movie = root.appending(path: "a-review.mp4")
            try Data().write(to: movie)
        }

        func remove() throws { try FileManager.default.removeItem(at: root) }
    }

    @Test func aSectionsCaptionsSwitchIsSavedWithTheGroup() throws {
        let fixture = try Fixture()
        defer { #expect(throws: Never.self) { try fixture.remove() } }
        let model = ExportModel(exporter: { _, _ in }, space: ExportModelTests.roomy)
        model.open(fixture.movie)
        model.ranges = [ExportRange(start: 0, end: 2), ExportRange(start: 3, end: 5)]
        model.saveGroups()
        let second = model.ranges[1]
        model.setShowsCaptions(false, for: second)

        #expect(model.ranges[0].showsCaptions)
        #expect(!model.ranges[1].showsCaptions)
        let group = model.groups[model.selectedGroupIndex]
        #expect(group.showsCaptions(at: 1))
        #expect(!group.showsCaptions(at: 4))
        #expect(
            LoopClipFiles.savedGroups(of: fixture.movie).flatMap(\.ranges).map(\.showsCaptions)
                == [true, false])

        let reopened = ExportModel(exporter: { _, _ in }, space: ExportModelTests.roomy)
        reopened.open(fixture.movie)
        #expect(reopened.ranges.map(\.showsCaptions) == [true, false])
    }

    @Test func olderGroupsDefaultToShowingCaptions() throws {
        let fixture = try Fixture()
        defer { #expect(throws: Never.self) { try fixture.remove() } }
        let model = ExportModel(exporter: { _, _ in }, space: ExportModelTests.roomy)
        model.open(fixture.movie)
        model.ranges = [ExportRange(start: 0, end: 2)]
        model.saveGroups()
        // A file written before the switch existed still reads as captions shown.
        let url = LoopClipFiles.groupsURL(of: fixture.movie)
        var payload = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        var groups = payload["groups"] as! [[String: Any]]
        var items = groups[0]["items"] as! [[String: Any]]
        for index in items.indices { items[index].removeValue(forKey: "showsCaptions") }
        groups[0]["items"] = items
        payload["groups"] = groups
        try JSONSerialization.data(withJSONObject: payload).write(to: url)
        #expect(
            LoopClipFiles.savedGroups(of: fixture.movie).flatMap(\.ranges).map(\.showsCaptions)
                == [true])
    }

    @Test func typedTransitionSecondsAreClamped() throws {
        let fixture = try Fixture()
        defer { #expect(throws: Never.self) { try fixture.remove() } }
        let model = ExportModel(exporter: { _, _ in }, space: ExportModelTests.roomy)
        model.open(fixture.movie)
        model.ranges = [ExportRange(start: 0, end: 2)]
        model.addLink(.movie(fixture.movie, group: "1"))
        let range = model.ranges[0]
        let link = model.items.compactMap(\.link).first?.id ?? UUID()
        model.setFadeSeconds(9, for: range)
        model.setFadeSeconds(0.01, forLink: link)
        model.setFadeSeconds(0.45)

        #expect(model.ranges[0].fadeSeconds == 3)
        #expect(model.items.compactMap(\.link).first?.fadeSeconds == 0.1)
        #expect(model.groups[model.selectedGroupIndex].fadeSeconds == 0.45)
    }
}
