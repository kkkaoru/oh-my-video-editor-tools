import AVFoundation
import CoreGraphics
import Foundation

/// The active picture inside a movie frame, excluding black letterbox bars. The pipeline may fit
/// a landscape source into a portrait delivery canvas; the Viewer's vertical crop must start from
/// this content rectangle so black bars are never kept in the crop.
enum CropContent {
    struct Normalized: Equatable, Sendable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double

        func rect(in frame: (width: Int, height: Int)) -> CGRect {
            CGRect(
                x: x * Double(frame.width), y: y * Double(frame.height),
                width: width * Double(frame.width), height: height * Double(frame.height))
        }
    }

    static func bounds(of movie: URL) async -> Normalized? {
        await Task.detached(priority: .utility) { () async -> Normalized? in
            let asset = AVURLAsset(url: movie)
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                let size = try? await track.load(.naturalSize),
                let transform = try? await track.load(.preferredTransform),
                let duration = try? await asset.load(.duration).seconds,
                duration > 0
            else { return nil }
            let upright = size.applying(transform)
            let frame = (
                width: Double(abs(upright.width)), height: Double(abs(upright.height))
            )
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 320, height: 320)
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
            var found: [Normalized] = []
            for fraction in [0.1, 0.3, 0.5, 0.7, 0.9] {
                let time = CMTime(seconds: duration * fraction, preferredTimescale: 600)
                guard let image = try? await generator.image(at: time).image else { continue }
                if let box = scan(image, frame: frame) { found.append(box) }
            }
            guard !found.isEmpty else { return nil }
            func median(_ values: [Double]) -> Double {
                let sorted = values.sorted()
                return sorted[sorted.count / 2]
            }
            return Normalized(
                x: median(found.map(\.x)), y: median(found.map(\.y)),
                width: median(found.map(\.width)), height: median(found.map(\.height)))
        }.value
    }

    private static func scan(_ image: CGImage, frame: (width: Double, height: Double)) -> Normalized? {
        let w = image.width
        let h = image.height
        guard w > 2, h > 2 else { return nil }
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard
            let context = CGContext(
                data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var minX = w
        var minY = h
        var maxX = -1
        var maxY = -1
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let luminance =
                    (Int(pixels[i]) * 299 + Int(pixels[i + 1]) * 587 + Int(pixels[i + 2]) * 114)
                    / 1000
                if luminance > 16 {
                    minX = min(minX, x)
                    minY = min(minY, y)
                    maxX = max(maxX, x)
                    maxY = max(maxY, y)
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        // CGContext row 0 is the image's bottom row; convert to top-left frame coordinates.
        let top = Double(h - 1 - maxY)
        let height = Double(maxY - minY + 1)
        return Normalized(
            x: Double(minX) / Double(w), y: top / Double(h),
            width: Double(maxX - minX + 1) / Double(w), height: height / Double(h))
    }
}
