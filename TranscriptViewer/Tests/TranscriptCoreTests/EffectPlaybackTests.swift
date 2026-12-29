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
        #expect(small.shadowOpacity == 0.25)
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

    @Test(.enabled(if: ProcessInfo.processInfo.environment["TV_EFFECT_PREVIEW"] != nil))
    func writesEffectShadowPreviewForFinder() throws {
        var effect = ClipEffect()
        effect.shadowDistance = 12
        effect.shadowBlur = 28
        let size = NSSize(width: 1080, height: 1920)
        let image: NSImage
        if let loaded = NSImage(contentsOfFile: effect.imagePath) {
            image = loaded
        } else {
            image = NSImage(size: NSSize(width: 512, height: 512))
            image.lockFocus()
            NSColor(calibratedRed: 0.95, green: 0.97, blue: 1, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: 512, height: 512).fill()
            image.unlockFocus()
        }
        let overlay = try #require(
            EffectRenderer.overlay(effect: effect, size: size, image: image))
        let rep = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(calibratedWhite: 0.92, alpha: 1).setFill()
        NSRect(origin: .zero, size: size).fill()
        let drawn = NSImage(size: size)
        drawn.addRepresentation(overlay.rep)
        drawn.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        let directory = try transcriptTestWorkRoot()
            .deletingLastPathComponent()
            .appending(path: "effect-shadow-preview", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let output = directory.appending(path: "販売期間-drop-shadow-preview.png")
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: output, options: .atomic)
        print("EFFECT_SHADOW_PREVIEW \(output.path(percentEncoded: false))")
    }
}
