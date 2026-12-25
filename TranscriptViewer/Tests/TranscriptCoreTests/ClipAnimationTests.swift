import Foundation
import Testing

@testable import TranscriptCore
@testable import TranscriptViewer

/// The animation dialog's values: a section's or group's fade seconds and image animation seconds
/// are saved with the group and read back by the viewer and the export (user, 2026-12-19).
@MainActor
struct ClipAnimationTests {
    struct Fixture {
        let root: URL
        let movie: URL

        @MainActor
        init() throws {
            root = try transcriptTestWorkRoot().appending(
                path: "clip-animation-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            movie = root.appending(path: "a-review.mp4")
            try Data().write(to: movie)
        }

        func remove() throws { try FileManager.default.removeItem(at: root) }
    }

    @Test func sectionAndGroupFadeSecondsAreSavedAndReadBack() throws {
        let fixture = try Fixture()
        defer { #expect(throws: Never.self) { try fixture.remove() } }
        let model = ExportModel(exporter: { _, _ in }, space: ExportModelTests.roomy)
        model.open(fixture.movie)
        model.ranges = [ExportRange(start: 0, end: 2), ExportRange(start: 3, end: 5)]
        model.setTransition(.fade)
        model.setFadeSeconds(0.8)
        let second = model.ranges[1]
        model.setTransition(.fade, for: second)
        model.setFadeSeconds(1.4, for: second)
        model.saveGroups()

        let reopened = ExportModel(exporter: { _, _ in }, space: ExportModelTests.roomy)
        reopened.open(fixture.movie)
        #expect(reopened.groups[reopened.selectedGroupIndex].fadeSeconds == 0.8)
        #expect(reopened.ranges[1].transition == .fade)
        #expect(reopened.ranges[1].fadeSeconds == 1.4)
    }

    @Test func imageAnimationSecondsAreSeparatelyEditableAndSaved() throws {
        let fixture = try Fixture()
        defer { #expect(throws: Never.self) { try fixture.remove() } }
        let model = ExportModel(exporter: { _, _ in }, space: ExportModelTests.roomy)
        model.open(fixture.movie)
        model.ranges = [ExportRange(start: 0, end: 4)]
        model.saveGroups()
        var range = model.ranges[0]
        range.imageEntryAnimation = .fade
        range.imageExitAnimation = .slide
        range.imageEntrySeconds = 0.7
        range.imageExitSeconds = 1.2
        model.update(range)

        #expect(model.ranges[0].entrySeconds == 0.7)
        #expect(model.ranges[0].exitSeconds == 1.2)
        let reopened = ExportModel(exporter: { _, _ in }, space: ExportModelTests.roomy)
        reopened.open(fixture.movie)
        #expect(reopened.ranges[0].imageEntrySeconds == 0.7)
        #expect(reopened.ranges[0].imageExitSeconds == 1.2)
    }

    @Test func exportUsesTheSectionsFadeSeconds() throws {
        let fixture = try Fixture()
        defer { #expect(throws: Never.self) { try fixture.remove() } }
        let model = ExportModel(exporter: { _, _ in }, space: ExportModelTests.roomy)
        model.open(fixture.movie)
        model.ranges = [ExportRange(start: 0, end: 4), ExportRange(start: 5, end: 9)]
        model.setTransition(.fade)
        model.setFadeSeconds(0.9)
        let second = model.ranges[1]
        model.setTransition(.fade, for: second)
        model.setFadeSeconds(1.6, for: second)
        let pieces = model.pieces()
        #expect(pieces.map(\.fadeSeconds) == [0.9, 1.6])
    }
}
