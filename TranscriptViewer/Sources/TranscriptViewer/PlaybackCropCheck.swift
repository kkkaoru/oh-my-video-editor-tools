import AVFoundation
import AVKit
import AppKit
import Foundation
import TranscriptCore

/// `--self-check-playback-crop MOVIE`: the crop enabled on a clip group zooms the original
/// footage in the player item's video composition while the player view, its controls and the
/// subtitle overlay keep their whole shape (user, 2026-12-23). Every issue prints PASS/FAIL so a
/// person and a program can see whether the app humans use reflects the fix.
@MainActor
enum PlaybackCropCheck {
    static func movie(_ arguments: [String]) -> URL? {
        guard let flag = arguments.firstIndex(of: "--self-check-playback-crop") else { return nil }
        let path = arguments.indices.contains(flag + 1) ? arguments[flag + 1] : ""
        return path.isEmpty ? nil : URL(fileURLWithPath: path)
    }

    static func run(movie: URL, session: PlaybackSession) async -> Int32 {
        setvbuf(stdout, nil, _IOLBF, 0)
        var failures = 0
        func report(_ name: String, _ ok: Bool, _ detail: String) {
            print("self-check-playback-crop \(name) \(ok ? "PASS" : "FAIL") \(detail)")
            if !ok { failures += 1 }
        }
        session.videos = [
            VideoTranscript(
                title: movie.deletingPathExtension().lastPathComponent, movieURL: movie,
                transcriptURL: movie, cues: [])
        ]
        session.selectedVideoID = movie
        session.openSelection()
        session.detailTab = .export
        guard
            await waitValue(
                30,
                {
                    session.export.frameSize != nil && session.export.faces != nil ? true : nil
                }) != nil
        else {
            report("loaded", false, "frame size or faces.json was not read")
            print("self-check-playback-crop FAIL failures=\(failures + 1)")
            return 2
        }
        guard let frame = session.export.frameSize, let faces = session.export.faces else {
            return 2
        }
        let firstRange = ExportRange(start: 0, end: 4)
        var override = ExportRange(start: 4, end: 8)
        override.cropZoom = 1.25
        let group = ExportGroup(
            name: "1", ranges: [firstRange, override], cropEnabled: true, cropZoom: 1.5)
        session.export.groups = [group]
        session.export.selectedGroupIndex = 0
        await session.refreshPlaybackCrop()
        let composition = session.player.currentItem?.videoComposition != nil
        report("composition", composition, "videoComposition=\(composition)")
        if let item = session.player.currentItem,
            let asset = item.asset as? AVURLAsset, let videoComposition = item.videoComposition
        {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.videoComposition = videoComposition
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            do {
                let image = try await generator.image(
                    at: CMTime(seconds: 0.5, preferredTimescale: 600)
                ).image
                let formats = session.playbackCropFormats()
                let sourceOK = formats.source == kCVPixelFormatType_32BGRA
                let outputOK = formats.output == kCVPixelFormatType_32BGRA
                let sizeOK = image.width == frame.width && image.height == frame.height
                let sourceName = formats.source.map { String(format: "0x%08x", $0) } ?? "nil"
                let outputName = formats.output.map { String(format: "0x%08x", $0) } ?? "nil"
                report(
                    "render", sourceOK && outputOK && sizeOK,
                    "image=\(image.width)x\(image.height) source=\(sourceName)"
                        + " output=\(outputName) expected=0x42475241")
            } catch {
                report("render", false, "image generation failed: \(error)")
            }
        }
        let track = FaceCrop.playbackTrack(
            frameCount: max(1, (faces.samples.last?.frame ?? 0) + 1),
            frame: (frame.width, frame.height), faces: faces, group: group)
        let trackOK =
            track.map { windows in
                !windows.isEmpty
                    && windows.allSatisfy {
                        $0.crop.fits(width: frame.width, height: frame.height)
                    }
            } ?? false
        report(
            "track", trackOK,
            "windows=\(track?.count ?? 0) frame=\(frame.width)x\(frame.height)")
        // The player view stays the whole box, not an enlarged crop of it; the subtitle overlay
        // stays the content's own size.
        guard
            let window = await waitValue(
                30, { NSApp.windows.first { $0.isVisible && $0.contentView != nil } })
        else {
            report("window", false, "no window appeared")
            print("self-check-playback-crop FAIL failures=\(failures + 1)")
            return 1
        }
        window.setContentSize(NSSize(width: 1100, height: 900))
        var measured = false
        for _ in 0..<60 {
            window.layoutIfNeeded()
            window.contentView?.layoutSubtreeIfNeeded()
            guard let root = window.contentView,
                let box = firstView(CropZoomView.self, in: root),
                let player = firstView(AVPlayerView.self, in: root),
                box.bounds.width > 0, box.bounds.height > 0
            else {
                try? await Task.sleep(for: .milliseconds(50))
                continue
            }
            measured = true
            let playerWhole =
                abs(player.frame.width - box.bounds.width) <= 1
                && abs(player.frame.height - box.bounds.height) <= 1
            let cropState = box.cropWindow == nil ? "nil" : "set"
            let aspectState = box.aspectRatio == nil ? "nil" : "set"
            let boxWhole = box.cropWindow == nil && box.aspectRatio == nil
            let detail =
                "box=\(Int(box.bounds.width))x\(Int(box.bounds.height))"
                + " player=\(Int(player.frame.width))x\(Int(player.frame.height))"
                + " crop=" + cropState + " aspect=" + aspectState
            report("player", playerWhole && boxWhole, detail)
            if let overlay = firstView(CaptionOverlayView.self, in: root),
                let content = overlay.superview
            {
                let inside =
                    abs(overlay.frame.width - content.bounds.width) <= 1
                    && abs(overlay.frame.height - content.bounds.height) <= 1
                let captionDetail =
                    "overlay=\(Int(overlay.frame.width))x\(Int(overlay.frame.height))"
                    + " content=\(Int(content.bounds.width))x\(Int(content.bounds.height))"
                report("captions", inside, captionDetail)
            } else {
                report("captions", false, "caption overlay not found")
            }
            break
        }
        if !measured {
            report("player", false, "the window has no player")
        }
        session.player.pause()
        session.export.verticalCropEnabled = true
        session.export.groups[0].cropEnabled = true
        session.export.setGroupCropZoom(1.0)
        await session.refreshPlaybackCrop()
        let beforeRedraws = session.pausedCropRedraws
        let beforeWindow = session.export.playbackCrop(at: 0.5)
        session.export.setGroupCropZoom(1.08)
        let kept108 = abs(session.export.groups[0].cropZoom - 1.08) < 0.0001
        await session.refreshPlaybackCrop()
        let afterWindow = session.export.playbackCrop(at: 0.5)
        let redrew = session.pausedCropRedraws > beforeRedraws
        report(
            "scale", kept108 && redrew && beforeWindow != afterWindow,
            "kept108=\(kept108) pausedRedraw=\(redrew) before=\(beforeWindow?.width ?? 0)"
                + " after=\(afterWindow?.width ?? 0)")
        session.export.verticalCropEnabled = false
        session.export.groups[0].cropEnabled = false
        await session.refreshPlaybackCrop()
        let detached = session.player.currentItem?.videoComposition == nil
        report("detach", detached, "videoComposition=\(detached ? "nil" : "set")")
        print("self-check-playback-crop \(failures == 0 ? "PASS" : "FAIL") failures=\(failures)")
        return failures == 0 ? 0 : 1
    }

    private static func waitValue<T>(
        _ seconds: Double, _ value: @MainActor () -> T?
    ) async -> T? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let found = value() { return found }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return value()
    }

    private static func firstView<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let found = view as? T { return found }
        for child in view.subviews {
            if let found = firstView(type, in: child) { return found }
        }
        return nil
    }
}
