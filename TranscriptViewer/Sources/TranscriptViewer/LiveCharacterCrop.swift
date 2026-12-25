import AVFoundation
import CoreGraphics
import Foundation
import Vision

/// Live character recognition for portrait playback: samples the current playback frame with
/// Vision (face, else human rectangle) and returns its normalized centre. The Viewer smooths the
/// centre and feeds the crop compositor, so no whole-video portrait copy is needed.
enum LiveCharacterCrop {
    static func faceCenter(
        url: URL, seconds: Double, near: (x: Double, y: Double)? = nil
    ) async -> (x: Double, y: Double)? {
        await Task.detached(priority: .utility) { () -> (x: Double, y: Double)? in
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 640, height: 640)
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.15, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = CMTime(seconds: 0.15, preferredTimescale: 600)
            let time = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
            guard let image = try? await generator.image(at: time).image else { return nil }
            func pick(_ boxes: [CGRect]) -> CGRect? {
                let valid = boxes.filter { $0.width > 0 && $0.height > 0 }
                guard !valid.isEmpty else { return nil }
                if let near,
                    let nearest = valid.min(by: {
                        let dx0 = $0.midX - near.x
                        let dy0 = 1.0 - $0.midY - near.y
                        let dx1 = $1.midX - near.x
                        let dy1 = 1.0 - $1.midY - near.y
                        return dx0 * dx0 + dy0 * dy0 < dx1 * dx1 + dy1 * dy1
                    })
                {
                    return nearest
                }
                return valid.max { $0.width * $0.height < $1.width * $1.height }
            }
            let face = VNDetectFaceRectanglesRequest()
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            if (try? handler.perform([face])) != nil,
                let boxes = face.results, let best = pick(boxes.map(\.boundingBox))
            {
                return (Double(best.midX), 1.0 - Double(best.midY))
            }
            let human = VNDetectHumanRectanglesRequest()
            if (try? handler.perform([human])) != nil,
                let boxes = human.results, let best = pick(boxes.map(\.boundingBox))
            {
                return (Double(best.midX), 1.0 - Double(best.midY))
            }
            return nil
        }.value
    }
}
