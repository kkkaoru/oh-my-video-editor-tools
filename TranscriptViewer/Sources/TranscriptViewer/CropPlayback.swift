import AVFoundation
import Accelerate
import CoreVideo
import Foundation

/// The playback crop track shared with the player item's video composition (user, 2026-12-23):
/// the video frames alone zoom around the face, while the player's controls and caption overlay
/// stay whole.
final class CropPlaybackState: @unchecked Sendable {
    private let lock = NSLock()
    private var track: [CropWindow]?
    private var liveFrom: CropWindow?
    private var liveTo: CropWindow?
    private var liveStart = 0.0
    private var liveDuration = 0.35
    private var rate = 30
    private var sourceFormat: OSType?
    private var outputFormat: OSType?

    func update(track: [CropWindow]?, rate: Int) {
        lock.lock()
        defer { lock.unlock() }
        self.track = track
        self.rate = max(1, rate)
    }

    /// Sets a live window immediately (used when recognition starts or stops).
    func setLive(_ window: CropWindow?) {
        lock.lock()
        defer { lock.unlock() }
        liveFrom = window
        liveTo = window
        liveStart = 0
        liveDuration = 0
    }

    /// Moves smoothly from the window currently shown to the new recognition window over
    /// duration seconds, so a face moving between samples does not jump the whole picture.
    func setLive(_ window: CropWindow?, at seconds: Double, duration: Double = 0.45) {
        guard let window else {
            setLive(nil)
            return
        }
        lock.lock()
        defer { lock.unlock() }
        let current = interpolatedLive(at: seconds)
        liveFrom = current ?? window
        liveTo = window
        liveStart = seconds
        liveDuration = max(0.01, duration)
    }

    /// The window for the frame at playback seconds, nil when no crop is active.
    func window(at seconds: Double) -> CropWindow? {
        lock.lock()
        defer { lock.unlock() }
        if let live = interpolatedLive(at: seconds) { return live }
        guard let track, !track.isEmpty else { return nil }
        let index = Int((max(0, seconds) * Double(rate)).rounded())
        return track[min(max(index, 0), track.count - 1)]
    }

    private func interpolatedLive(at seconds: Double) -> CropWindow? {
        guard let to = liveTo else { return nil }
        guard let from = liveFrom, liveDuration > 0 else { return to }
        let progress = min(1, max(0, (seconds - liveStart) / liveDuration))
        if progress >= 1 { return to }
        func mix(_ a: Int, _ b: Int) -> Int {
            Int((Double(a) + (Double(b) - Double(a)) * progress).rounded())
        }
        return CropWindow(
            x: mix(from.x, to.x), y: mix(from.y, to.y),
            width: max(2, mix(from.width, to.width)),
            height: max(2, mix(from.height, to.height)))
    }

    func recordFormats(source: OSType, output: OSType) {
        lock.lock()
        defer { lock.unlock() }
        sourceFormat = source
        outputFormat = output
    }

    func formats() -> (source: OSType?, output: OSType?) {
        lock.lock()
        defer { lock.unlock() }
        return (sourceFormat, outputFormat)
    }
}

/// One instruction for the playback crop compositor: one source track, the movie's full canvas.
final class CropCompositionInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = false
    nonisolated(unsafe) let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid
    let trackID: CMPersistentTrackID
    let state: CropPlaybackState

    init(timeRange: CMTimeRange, trackID: CMPersistentTrackID, state: CropPlaybackState) {
        self.timeRange = timeRange
        self.trackID = trackID
        self.state = state
        requiredSourceTrackIDs = [NSNumber(value: trackID)]
    }
}

/// Crops each frame of the original footage to its face window and scales it back to the movie's
/// canvas with Accelerate vImage. The player view itself is never scaled, so its controls and
/// the subtitle overlay keep their places (user, 2026-12-23).
final class CropCompositor: NSObject, AVVideoCompositing {
    /// Only 32BGRA: the vImage crop/scale reads packed 4-byte pixels, so a planar 4:2:0
    /// source would be misread as diagonal garbage (user, 2026-12-24).
    let sourcePixelBufferAttributes: [String: any Sendable]? = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
    ]
    let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
    ]

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        autoreleasepool {
            guard
                let instruction = request.videoCompositionInstruction
                    as? CropCompositionInstruction,
                let destination = request.renderContext.newPixelBuffer(),
                let source = request.sourceFrame(byTrackID: instruction.trackID)
            else {
                request.finish(with: CropCompositorError.noFrame)
                return
            }
            instruction.state.recordFormats(
                source: CVPixelBufferGetPixelFormatType(source),
                output: CVPixelBufferGetPixelFormatType(destination))
            do {
                try scale(
                    source, crop: instruction.state.window(at: request.compositionTime.seconds),
                    to: destination)
                request.finish(withComposedVideoFrame: destination)
            } catch {
                request.finish(with: error)
            }
        }
    }

    private func scale(
        _ source: CVPixelBuffer, crop: CropWindow?, to target: CVPixelBuffer
    ) throws {
        guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else {
            throw CropCompositorError.noFrame
        }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(target, []) == kCVReturnSuccess else {
            throw CropCompositorError.noFrame
        }
        defer { CVPixelBufferUnlockBaseAddress(target, []) }
        guard CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA else {
            throw CropCompositorError.unsupportedSourceFormat(
                CVPixelBufferGetPixelFormatType(source))
        }
        guard CVPixelBufferGetPixelFormatType(target) == kCVPixelFormatType_32BGRA else {
            throw CropCompositorError.unsupportedOutputFormat(
                CVPixelBufferGetPixelFormatType(target))
        }
        guard let sourceBase = CVPixelBufferGetBaseAddress(source),
            let targetBase = CVPixelBufferGetBaseAddress(target)
        else { throw CropCompositorError.noFrame }
        let sourceWidth = CVPixelBufferGetWidth(source)
        let sourceHeight = CVPixelBufferGetHeight(source)
        let sourceRowBytes = CVPixelBufferGetBytesPerRow(source)
        let targetWidth = CVPixelBufferGetWidth(target)
        let targetHeight = CVPixelBufferGetHeight(target)
        let targetRowBytes = CVPixelBufferGetBytesPerRow(target)
        let window: CropWindow
        if let crop, crop.width > 0, crop.height > 0 {
            let x = min(max(0, crop.x), max(0, sourceWidth - 1))
            let y = min(max(0, crop.y), max(0, sourceHeight - 1))
            let width = min(crop.width, sourceWidth - x)
            let height = min(crop.height, sourceHeight - y)
            window = CropWindow(x: x, y: y, width: max(2, width), height: max(2, height))
        } else {
            window = CropWindow(
                x: 0, y: 0, width: sourceWidth, height: sourceHeight)
        }
        var sourceImage = vImage_Buffer(
            data: sourceBase.advanced(by: window.y * sourceRowBytes + window.x * 4),
            height: vImagePixelCount(window.height),
            width: vImagePixelCount(window.width),
            rowBytes: sourceRowBytes)
        var targetImage = vImage_Buffer(
            data: targetBase,
            height: vImagePixelCount(targetHeight),
            width: vImagePixelCount(targetWidth),
            rowBytes: targetRowBytes)
        let error = vImageScale_ARGB8888(
            &sourceImage, &targetImage, nil, vImage_Flags(kvImageHighQualityResampling))
        guard error == kvImageNoError else { throw CropCompositorError.scaleFailed(error) }
    }
}

enum CropCompositorError: Error {
    case noFrame
    case unsupportedSourceFormat(OSType)
    case unsupportedOutputFormat(OSType)
    case scaleFailed(vImage_Error)
}

enum CropPlayback {
    static func composition(
        duration: CMTime, renderSize: CGSize, frameDuration: CMTime,
        trackID: CMPersistentTrackID, state: CropPlaybackState
    ) -> AVMutableVideoComposition {
        let video = AVMutableVideoComposition()
        video.renderSize = renderSize
        video.frameDuration = frameDuration
        video.customVideoCompositorClass = CropCompositor.self
        video.instructions = [
            CropCompositionInstruction(
                timeRange: CMTimeRange(start: .zero, duration: duration), trackID: trackID,
                state: state)
        ]
        return video
    }
}
