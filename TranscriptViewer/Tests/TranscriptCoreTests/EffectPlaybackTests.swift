import AVFoundation
import Foundation
import SwiftUI
import Testing
import TranscriptCore
import ViewInspector

@testable import TranscriptViewer

@MainActor
struct EffectPlaybackTests {
    struct Fixture {
        let root: URL
        let movie: URL
        let effectMovie: URL

        init() throws {
            root = try transcriptTestWorkRoot().appending(
                path: "effect-playback-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            movie = root.appending(path: "movie.mp4")
            effectMovie = root.appending(path: "effect.mp4")
            try Data().write(to: movie)
            try Data().write(to: effectMovie)
        }

        func remove() throws { try FileManager.default.removeItem(at: root) }
    }

    @Test func effectPreviewLoopsUntilStoppedAndDoesNotCarryPlaybackOver() throws {
        let fixture = try Fixture()
        defer { #expect(throws: Never.self) { try fixture.remove() } }
        let effect = ClipEffect()
        let piece = ExportJoin.Piece(
            movie: fixture.effectMovie, ranges: [ExportRange(start: 0, end: 1)],
            transition: nil, fadeSeconds: 0.5, effect: effect)
        let session = PlaybackSession()
        session.videos = [
            VideoTranscript(
                title: "movie", movieURL: fixture.movie, transcriptURL: fixture.movie, cues: [])
        ]
        session.selectedVideoID = fixture.movie
        session.openSelection()

        session.playEffect(piece)
        #expect(session.playingEffectID == effect.id)
        #expect(session.joinPlaying?.movie == fixture.effectMovie)
        #expect(session.joinRangeIndex == 0)

        session.updateCue(at: 0.2)
        session.updateCue(at: 1.2)
        #expect(session.playingEffectID == effect.id)
        #expect(session.joinPlaying?.movie == fixture.effectMovie)

        session.stopEffectPlayback()
        #expect(session.joinPlaying == nil)
        #expect(session.playingEffectID == nil)
        #expect(session.playingVideoID == fixture.movie)
        #expect(!session.videoBGM.sequence)
        #expect(session.player.timeControlStatus != .playing)
        session.player.replaceCurrentItem(with: nil)
    }

    @Test func effectBoxShadowValueIsAdjustableAndProbeMeasuresActualOutput() throws {
        var small = ClipEffect()
        small.shadowDistance = 4
        small.shadowBlur = 8
        let smallProbe = try #require(EffectRenderer.shadowProbe(effect: small))
        #expect(smallProbe.offsetY == -1)
        #expect(smallProbe.blurPx == 2)
        #expect(smallProbe.opaqueDarkEdgePixels == 0)

        var large = small
        large.shadowDistance = 24
        large.shadowBlur = 40
        let largeProbe = try #require(EffectRenderer.shadowProbe(effect: large))
        #expect(largeProbe.offsetY == -6)
        #expect(largeProbe.blurPx == 10)
        #expect(largeProbe.opaqueDarkEdgePixels == 0)
        #expect(
            max(largeProbe.lowerShadowExtent, largeProbe.upperShadowExtent)
                > max(smallProbe.lowerShadowExtent, smallProbe.upperShadowExtent))
    }

    @Test func effectSheetExposesAdjustableShadowFields() throws {
        let sheet = ClipEffectSheet(model: ExportModel(), captions: nil, effect: ClipEffect())
        #expect(throws: Never.self) {
            try sheet.inspect().find(viewWithAccessibilityLabel: "影の距離")
        }
        #expect(throws: Never.self) {
            try sheet.inspect().find(viewWithAccessibilityLabel: "影のぼかし")
        }
    }

    @Test func effectRowOffersAPlayButtonForRepeatedPlayback() throws {
        let session = PlaybackSession()
        let row = ExportPanel(session: session).effectRow(ClipEffect())
        #expect(
            throws: Never.self,
            "the clipping-group effect row should offer a play button"
        ) {
            try row.inspect().find(viewWithAccessibilityLabel: "エフェクトを再生")
        }
    }
}
