import AppKit
import AVFoundation
import CaptionRender
import CoreImage
import CoreText
import SwiftUI
import TranscriptCore

/// How an effect picture enters the frame.
enum EffectAnimation: String, CaseIterable, Identifiable, Codable, Sendable {
    case none, fade, slideUp, slideDown, slideLeft, slideRight
    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: "アニメーション無し"
        case .fade: "フェード"
        case .slideUp: "スライドイン（下から上）"
        case .slideDown: "スライドイン（上から下）"
        case .slideLeft: "スライドイン（右から左）"
        case .slideRight: "スライドイン（左から右）"
        }
    }
}

/// One effect inserted between clipping items: a still background frame from the preceding
/// movie, an image and text, and a sound effect.
struct ClipEffect: Identifiable, Equatable, Codable, Sendable {
    let id: UUID
    var imagePath: String = "/Volumes/m.2-ssd/movie/effect-assets/goods.png"
    var soundGroup: String? = "かみぬき"
    var soundID: String? = "kaminnuki-2"
    var extraSeconds: Double = 0.5
    /// Seconds to wait before the SE starts; part of the effect's displayed duration.
    var soundDelaySeconds: Double? = nil
    var text: String = "販売期間\n12/18 19:00 〜 2/8 00:00"
    var backgroundColor: String = "#2FB0EE"
    var backgroundGradientTop: String = "#97D8F7"
    var backgroundOpacity: Double = 1
    var shadowEnabled: Bool = true
    var shadowColor: String = "#000000"
    var shadowOpacity: Double = 0.25
    /// Downward shadow distance at the 1080-wide canvas; nil uses the default.
    var shadowDistance: Double? = 12
    /// Shadow blur radius at the 1080-wide canvas; nil uses the default.
    var shadowBlur: Double? = 28
    var fontFamily: String = "NotoSansJP-Thin_Bold"
    var fontSize: Double = 82.9558
    var fontColor: String = "#FFFFFF"
    var borderColor: String = "#666666"
    var textAlignment: String = "center"
    var padding: Double = 24
    var animation: EffectAnimation = .none
    var positionMode: CaptionLayout.Mode = .center
    var offsetX: Double = 0
    var offsetY: Double = 0

    init(id: UUID = UUID()) { self.id = id }

    /// A new effect with the same settings as an Effects Library preset.
    init(id: UUID = UUID(), copying other: ClipEffect) {
        self.id = id
        imagePath = other.imagePath
        soundGroup = other.soundGroup
        soundID = other.soundID
        extraSeconds = other.extraSeconds
        soundDelaySeconds = other.soundDelaySeconds
        text = other.text
        backgroundColor = other.backgroundColor
        backgroundGradientTop = other.backgroundGradientTop
        backgroundOpacity = other.backgroundOpacity
        shadowEnabled = other.shadowEnabled
        shadowColor = other.shadowColor
        shadowOpacity = other.shadowOpacity
        shadowDistance = other.shadowDistance
        shadowBlur = other.shadowBlur
        fontFamily = other.fontFamily
        fontSize = other.fontSize
        fontColor = other.fontColor
        borderColor = other.borderColor
        textAlignment = other.textAlignment
        padding = other.padding
        animation = other.animation
        positionMode = other.positionMode
        offsetX = other.offsetX
        offsetY = other.offsetY
    }
}

/// Draws and encodes one effect clip from the preceding movie's last frame and its SE.
@MainActor
enum EffectRenderer {
    nonisolated static let defaultShadowDistance: Double = 12
    nonisolated static let defaultShadowBlur: Double = 28

    /// The box's drop shadow for the effect's adjustable distance and blur; the former short
    /// stroke shadow read as a black border.
    nonisolated static func shadowSpec(
        scale: CGFloat, distance: Double? = nil, blur: Double? = nil
    ) -> (offsetY: CGFloat, blur: CGFloat) {
        let distance = max(0, distance ?? defaultShadowDistance)
        let blur = max(0, blur ?? defaultShadowBlur)
        return (
            offsetY: -CGFloat(distance) * scale,
            blur: max(1, CGFloat(blur) * scale)
        )
    }

    struct EffectOverlay {
        let rep: NSBitmapImageRep
        let textRect: NSRect
    }

    /// Draws the transparent effect overlay (image, shadowed box, text) into a bitmap. The
    /// shadow probe shares this exact drawing path so checks measure the renderer's real output.
    static func overlay(effect: ClipEffect, size: NSSize, image: NSImage) -> EffectOverlay? {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.clear.setFill()
        NSRect(origin: .zero, size: size).fill()
        let safe = NSRect(x: size.width * 0.06, y: size.height * 0.06,
                          width: size.width * 0.88, height: size.height * 0.88)
        let ratio = image.size.width / max(1, image.size.height)
        var imageSize = NSSize(width: safe.width, height: safe.width / ratio)
        if imageSize.height > safe.height * 0.66 {
            imageSize = NSSize(width: safe.height * 0.66 * ratio, height: safe.height * 0.66)
        }
        // Sizes are written against the 1080-wide subtitle canvas and scaled to this frame.
        let scale = size.width / 1080
        let padding = max(0, CGFloat(effect.padding) * scale)
        var fontSize = max(1, CGFloat(effect.fontSize) * scale)
        let lines = effect.text.components(separatedBy: "\n")
        func line(_ text: String, _ font: NSFont) -> CTLine {
            CTLineCreateWithAttributedString(NSAttributedString(
                string: text,
                attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font as CTFont,
                    NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
                ]))
        }
        var font = NSFont(name: effect.fontFamily, size: fontSize)
            ?? NSFont.systemFont(ofSize: fontSize, weight: .bold)
        let contentWidth = max(1, imageSize.width - padding * 2)
        let widest = lines.map { CGFloat(CTLineGetTypographicBounds(line($0, font), nil, nil, nil)) }.max() ?? 0
        if widest > contentWidth {
            fontSize *= contentWidth / widest
            font = NSFont(name: effect.fontFamily, size: fontSize)
                ?? NSFont.systemFont(ofSize: fontSize, weight: .bold)
        }
        let ctFont = font as CTFont
        let ascent = CTFontGetAscent(ctFont)
        let descent = CTFontGetDescent(ctFont)
        let leading = CTFontGetLeading(ctFont)
        let lineHeight = ascent + descent + leading
        let textHeight = max(40 * scale, CGFloat(lines.count) * lineHeight + padding * 2)
        let totalHeight = imageSize.height + padding + textHeight
        let y: CGFloat = switch effect.positionMode {
        case .top, .aboveFace, .plan: safe.maxY - totalHeight
        case .bottom: safe.minY
        default: safe.midY - totalHeight / 2
        }
        let x = safe.midX - imageSize.width / 2 + CGFloat(effect.offsetX) * scale
        let imageRect = NSRect(
            x: x, y: y + textHeight + padding + CGFloat(effect.offsetY) * scale,
            width: imageSize.width, height: imageSize.height)
        let edgeRadius = max(1, min(image.size.width, image.size.height) * 0.025)
        (Self.edgeBlurred(image, radius: edgeRadius) ?? image).draw(
            in: imageRect, from: .zero, operation: .sourceOver, fraction: 1)
        let textRect = NSRect(
            x: x, y: y + CGFloat(effect.offsetY) * scale, width: imageSize.width, height: textHeight)
        let bgColor = NSColor(hex: effect.backgroundColor) ?? .clear
        let topColor = NSColor(hex: effect.backgroundGradientTop) ?? bgColor
        if let cg = NSGraphicsContext.current?.cgContext {
            cg.saveGState()
            if effect.shadowEnabled {
                let shadowColor = (NSColor(hex: effect.shadowColor) ?? .black)
                    .withAlphaComponent(effect.shadowOpacity).cgColor
                let shadow = Self.shadowSpec(
                    scale: scale, distance: effect.shadowDistance, blur: effect.shadowBlur)
                cg.setShadow(
                    offset: CGSize(width: 0, height: shadow.offsetY),
                    blur: shadow.blur, color: shadowColor)
            }
            bgColor.withAlphaComponent(effect.backgroundOpacity).setFill()
            textRect.fill()
            cg.restoreGState()
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: [
                    topColor.withAlphaComponent(effect.backgroundOpacity).cgColor,
                    bgColor.withAlphaComponent(effect.backgroundOpacity).cgColor,
                ] as CFArray, locations: [0, 1]
            ) {
                cg.saveGState()
                cg.clip(to: textRect)
                cg.drawLinearGradient(
                    gradient, start: CGPoint(x: textRect.midX, y: textRect.maxY),
                    end: CGPoint(x: textRect.midX, y: textRect.minY), options: [])
                cg.restoreGState()
            }
            // The box uses only its long soft drop shadow; the former short stroke shadow read as a
            // black border around the light gradient (user, 2026-12-25).
            // CoreText draws the fill and rim in separate passes; drawing them in one
            // NSAttributedString pass left hatched glyph artifacts at reduced sizes.
            cg.saveGState()
            cg.setLineJoin(.round)
            cg.setLineWidth(max(1, 3 * scale))
            cg.setStrokeColor((NSColor(hex: effect.borderColor) ?? .darkGray).cgColor)
            cg.setFillColor((NSColor(hex: effect.fontColor) ?? .white).cgColor)
            let content = textRect.insetBy(dx: padding, dy: padding)
            for (index, value) in lines.enumerated() {
                let ctLine = line(value, font)
                let width = CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
                let drawX: CGFloat = switch effect.textAlignment {
                case "left": content.minX
                case "right": content.maxX - width
                default: content.midX - width / 2
                }
                let position = CGPoint(
                    x: drawX, y: content.maxY - ascent - CGFloat(index) * lineHeight)
                cg.textPosition = position
                cg.setTextDrawingMode(.stroke)
                CTLineDraw(ctLine, cg)
                cg.textPosition = position
                cg.setTextDrawingMode(.fill)
                CTLineDraw(ctLine, cg)
            }
            cg.restoreGState()
        }
        NSGraphicsContext.restoreGraphicsState()
        return EffectOverlay(rep: rep, textRect: textRect)
    }

    struct ShadowProbe: Codable, Equatable, Sendable {
        let shadowEnabled: Bool
        let distance: Double
        let blur: Double
        let offsetY: Double
        let blurPx: Double
        let opaqueDarkEdgePixels: Int
        let lowerShadowExtent: Int
        let upperShadowExtent: Int
        let lowerShadowPeakAlpha: Double
        let upperShadowPeakAlpha: Double
    }

    /// Renders the actual overlay with a synthetic image and measures the box shadow pixels, so
    /// tests and --self-check-effect-shadow can verify logic and output without a movie/ffmpeg.
    static func shadowProbe(
        effect: ClipEffect, width: Int = 270, height: Int = 480
    ) -> ShadowProbe? {
        let size = NSSize(width: width, height: height)
        guard let image = probeImage(),
            let drawn = overlay(effect: effect, size: size, image: image)
        else { return nil }
        let rect = drawn.textRect
        let rep = drawn.rep
        func pixel(_ x: Int, _ y: Int) -> (r: Double, g: Double, b: Double, a: Double) {
            guard x >= 0, x < width, y >= 0, y < height,
                let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
            else { return (0, 0, 0, 0) }
            return (
                Double(color.redComponent), Double(color.greenComponent),
                Double(color.blueComponent), Double(color.alphaComponent)
            )
        }
        let midX = min(max(Int(rect.midX.rounded()), 0), width - 1)
        // Drawing uses bottom-left AppKit coordinates while colorAt(x:y:) is top-left; convert
        // the box's NS rect into bitmap rows so "below" means below the box on screen.
        let minY = height - Int(rect.minY.rounded())
        let maxY = height - Int(rect.maxY.rounded()) - 1
        func extent(from start: Int, step: Int) -> (Int, Double) {
            var last = 0
            var peak = 0.0
            var distance = 1
            while distance < max(width, height) {
                let y = start + step * distance
                if y < 0 || y >= height { break }
                let alpha = pixel(midX, y).a
                if alpha > 0.02 {
                    last = distance
                    peak = max(peak, alpha)
                } else if distance > 8 && alpha <= 0.005 {
                    break
                }
                distance += 1
            }
            return (last, peak)
        }
        let lower = extent(from: minY, step: 1)
        let upper = extent(from: maxY, step: -1)
        var opaqueDark = 0
        let x0 = max(0, Int(rect.minX.rounded()))
        let x1 = min(width - 1, Int(rect.maxX.rounded()))
        if x1 >= x0 {
            for x in stride(from: x0, through: x1, by: 2) {
                for y in [minY, maxY] where y >= 0 && y < height {
                    let p = pixel(x, y)
                    if p.a > 0.9 && max(p.r, p.g, p.b) < 0.45 { opaqueDark += 1 }
                }
            }
        }
        let spec = shadowSpec(
            scale: CGFloat(width) / 1080, distance: effect.shadowDistance, blur: effect.shadowBlur)
        return ShadowProbe(
            shadowEnabled: effect.shadowEnabled,
            distance: max(0, effect.shadowDistance ?? defaultShadowDistance),
            blur: max(0, effect.shadowBlur ?? defaultShadowBlur),
            offsetY: Double(spec.offsetY), blurPx: Double(spec.blur),
            opaqueDarkEdgePixels: opaqueDark,
            lowerShadowExtent: lower.0, upperShadowExtent: upper.0,
            lowerShadowPeakAlpha: lower.1, upperShadowPeakAlpha: upper.1)
    }

    private static func probeImage() -> NSImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        guard let image = context.makeImage() else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: 64, height: 64))
    }

    static func render(
        _ effect: ClipEffect, backgroundMovie: URL, backgroundSeconds: Double,
        checkout: URL, output: URL, sound: SETrack?, crop: CaptionCropRect? = nil,
        canvas: (width: Int, height: Int)? = nil, drawOverlay: Bool = true
    ) async -> Double? {
        let fm = FileManager.default
        let folder = checkout.appending(path: "edits/work/effects", directoryHint: .isDirectory)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let stem = effect.id.uuidString
        let bg = folder.appending(path: "\(stem)-bg.png")
        let overlay = folder.appending(path: "\(stem)-overlay.png")
        let ffmpeg = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        func run(_ args: [String]) async -> Bool {
            let r = await BGMLibraryModel.run(
                ffmpeg, args, in: folder,
                environment: ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"])
            return r.status == 0
        }
        try? fm.removeItem(at: bg)
        let seek = max(0, backgroundSeconds - 0.05)
        var bgArgs = [
            "-nostdin", "-y", "-v", "error", "-ss", String(seek), "-i",
            backgroundMovie.path(percentEncoded: false),
        ]
        var filters: [String] = []
        if let crop {
            filters.append("crop=\(crop.width):\(crop.height):\(crop.x):\(crop.y)")
        }
        if let canvas {
            filters.append("scale=\(canvas.width):\(canvas.height)")
        }
        if !filters.isEmpty { bgArgs += ["-vf", filters.joined(separator: ",")] }
        bgArgs += ["-frames:v", "1", bg.path(percentEncoded: false)]
        guard await run(bgArgs), let bgImage = NSImage(contentsOf: bg) else { return nil }
        let size = bgImage.size
        if drawOverlay {
            guard let image = NSImage(contentsOfFile: effect.imagePath),
                let drawn = Self.overlay(effect: effect, size: size, image: image)
            else { return nil }
            try? drawn.rep.representation(using: .png, properties: [:])?.write(
                to: overlay, options: .atomic)
        }
        var audioDuration = 0.0
        if let sound {
            audioDuration = (try? await AVURLAsset(url: sound.audioURL).load(.duration).seconds) ?? 0
        }
        let delay = sound == nil ? 0 : max(0, effect.soundDelaySeconds ?? 0)
        let duration = max(0.2, delay + audioDuration + max(0, effect.extraSeconds))
        var effectGain = 0.0
        if let sound,
            let speaker = await Self.meanVolume(
                backgroundMovie, start: max(0, backgroundSeconds - 5), length: 5,
                ffmpeg: ffmpeg, in: folder),
            let se = await Self.meanVolume(sound.audioURL, ffmpeg: ffmpeg, in: folder)
        {
            effectGain = min(12, max(-24, speaker - se))
        }
        try? fm.removeItem(at: output)
        let fade = effect.animation == .fade
        let fadeFilter = fade ? "fade=t=in:st=0:d=0.35:alpha=1," : ""
        let xExpr: String = switch effect.animation {
        case .slideLeft: "W*(1-min(1,t/0.35))"
        case .slideRight: "-W*(1-min(1,t/0.35))"
        default: "0"
        }
        let yExpr: String = switch effect.animation {
        case .slideUp: "H*(1-min(1,t/0.35))"
        case .slideDown: "-H*(1-min(1,t/0.35))"
        default: "0"
        }
        let targetWidth = canvas?.width ?? Int(size.width)
        let targetHeight = canvas?.height ?? Int(size.height)
        var bgFilters: [String] = []
        if let crop {
            bgFilters.append("crop=\(crop.width):\(crop.height):\(crop.x):\(crop.y)")
        }
        bgFilters.append("scale=\(targetWidth):\(targetHeight)")
        bgFilters.append("fps=30")
        bgFilters.append("tpad=stop_mode=clone:stop_duration=\(duration)")
        let bgFilter = bgFilters.joined(separator: ",")
        var args = [
            "-nostdin", "-y", "-v", "error", "-ss", String(seek), "-t", String(duration),
            "-i", backgroundMovie.path(percentEncoded: false),
        ]
        if drawOverlay {
            args += [
                "-loop", "1", "-framerate", "30", "-t", String(duration),
                "-i", overlay.path(percentEncoded: false),
            ]
        }
        let soundIndex = drawOverlay ? 2 : 1
        if let sound {
            args += ["-i", sound.audioURL.path(percentEncoded: false)]
        } else {
            // Every piece in a join carries sound: a soundless effect gets a silent track so the
            // join's concat still has an audio stream to take (user, 2026-12-25).
            args += [
                "-f", "lavfi", "-t", String(duration),
                "-i", "anullsrc=channel_layout=stereo:sample_rate=48000",
            ]
        }
        let audioFilter: String
        if sound != nil {
            let delayFilter = delay > 0
                ? "adelay=\(Int((delay * 1000).rounded())):all=1," : ""
            audioFilter =
                ";[\(soundIndex):a]\(delayFilter)volume=\(String(format: "%.2f", effectGain))dB,apad=whole_dur=\(duration)[a]"
        } else {
            audioFilter = ";[\(soundIndex):a]apad=whole_dur=\(duration)[a]"
        }
        let videoFilter =
            drawOverlay
            ? "[0:v]\(bgFilter)[bg];[1:v]\(fadeFilter)format=rgba[ov];[bg][ov]overlay=x='\(xExpr)':y='\(yExpr)':shortest=1,format=yuv420p[v]"
            : "[0:v]\(bgFilter),format=yuv420p[v]"
        args += ["-filter_complex", "\(videoFilter)\(audioFilter)", "-map", "[v]"]
        args += ["-map", "[a]", "-c:a", "aac", "-b:a", "192k"]
        args += ["-t", String(duration), "-r", "30", "-c:v", "libx264", "-preset", "fast",
                 "-crf", "16", "-pix_fmt", "yuv420p", "-movflags", "+faststart",
                 output.path(percentEncoded: false)]
        guard await run(args) else { return nil }
        return duration
    }

    /// Draws already-rendered effects over a finished movie at their own timeline positions,
    /// after the high-quality pass, so the super-resolution model never shifts their colors
    /// (user, 2026-12-25).
    static func apply(
        _ placements: [(effect: ClipEffect, start: Double, duration: Double)], to movie: URL
    ) async -> Bool {
        guard !placements.isEmpty else { return true }
        let fm = FileManager.default
        guard let size = await CropSettings.frameSize(of: movie),
            let track = try? await AVURLAsset(url: movie).loadTracks(withMediaType: .video)
                .first,
            let fps = try? await track.load(.nominalFrameRate)
        else { return false }
        let rate = max(1, Int(fps.rounded()))
        let folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appending(path: "edits/work/effects", directoryHint: .isDirectory)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let ffmpeg = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        let canvas = NSSize(width: size.width, height: size.height)
        var current = movie
        for placement in placements {
            let effect = placement.effect
            guard let image = NSImage(contentsOfFile: effect.imagePath),
                let drawn = Self.overlay(effect: effect, size: canvas, image: image)
            else { return false }
            let overlay = folder.appending(path: "\(effect.id.uuidString)-overlay.png")
            try? drawn.rep.representation(using: .png, properties: [:])?.write(
                to: overlay, options: .atomic)
            let start = placement.start
            let end = start + placement.duration
            let fade = effect.animation == .fade ? "fade=t=in:st=0:d=0.35:alpha=1," : ""
            let xExpr: String = switch effect.animation {
            case .slideLeft: "W*(1-min(1,(t-\(start))/0.35))"
            case .slideRight: "-W*(1-min(1,(t-\(start))/0.35))"
            default: "0"
            }
            let yExpr: String = switch effect.animation {
            case .slideUp: "H*(1-min(1,(t-\(start))/0.35))"
            case .slideDown: "-H*(1-min(1,(t-\(start))/0.35))"
            default: "0"
            }
            let output = movie.deletingLastPathComponent().appending(
                path: movie.deletingPathExtension().lastPathComponent
                    + "-effect-\(effect.id.uuidString.prefix(8)).mp4")
            try? fm.removeItem(at: output)
            let args = [
                "-nostdin", "-y", "-v", "error",
                "-i", current.path(percentEncoded: false),
                "-loop", "1", "-framerate", String(rate), "-t", String(placement.duration),
                "-i", overlay.path(percentEncoded: false),
                "-filter_complex",
                "[1:v]\(fade)format=rgba,setpts=PTS+\(start)/TB[ov];"
                    + "[0:v][ov]overlay=x='\(xExpr)':y='\(yExpr)'"
                    + ":enable='between(t,\(start),\(end))':eof_action=pass:shortest=0[v]",
                "-map", "[v]", "-map", "0:a?",
                "-c:v", "libx264", "-preset", "fast", "-crf", "12",
                "-pix_fmt", "yuv420p", "-c:a", "copy", "-movflags", "+faststart",
                output.path(percentEncoded: false),
            ]
            let result = await BGMLibraryModel.run(
                ffmpeg, args, in: folder,
                environment: ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"])
            try? fm.removeItem(at: overlay)
            guard result.status == 0 else { return false }
            if current != movie { try? fm.removeItem(at: current) }
            current = output
        }
        if current != movie {
            _ = try? fm.replaceItemAt(movie, withItemAt: current)
        }
        return true
    }

    /// Mean volume in dBFS of a movie's or SE's audio, for matching an effect's SE to the
    /// speaker level of the footage it follows.
    static func meanVolume(
        _ url: URL, start: Double? = nil, length: Double? = nil, ffmpeg: URL, in folder: URL
    ) async -> Double? {
        var args = ["-nostdin", "-v", "info"]
        if let start { args += ["-ss", String(start)] }
        if let length { args += ["-t", String(length)] }
        args += ["-i", url.path(percentEncoded: false), "-vn", "-af", "volumedetect",
                 "-f", "null", "-"]
        let result = await BGMLibraryModel.run(
            ffmpeg, args, in: folder,
            environment: ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"])
        for line in result.output.split(separator: "\n") where line.contains("mean_volume:") {
            let parts = line.split(separator: " ")
            if let index = parts.firstIndex(where: { $0 == "mean_volume:" }),
                index + 1 < parts.count, let value = Double(parts[index + 1])
            {
                return value
            }
        }
        return nil
    }

    /// Blurs only the image's outer edges, leaving the center sharp.
    static func edgeBlurred(_ image: NSImage, radius: CGFloat) -> NSImage? {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        let input = CIImage(cgImage: source)
        let extent = input.extent
        guard extent.width > 1, extent.height > 1 else { return image }
        let width = Int(extent.width), height = Int(extent.height)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let ctx = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let w = CGFloat(width), h = CGFloat(height)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let band = max(1, min(w, h) * 0.01)
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: band))
        ctx.fill(CGRect(x: 0, y: h - band, width: w, height: band))
        ctx.fill(CGRect(x: 0, y: 0, width: band, height: h))
        ctx.fill(CGRect(x: w - band, y: 0, width: band, height: h))
        guard let maskCG = ctx.makeImage() else { return nil }
        let mask = CIImage(cgImage: maskCG).clampedToExtent()
            .applyingGaussianBlur(sigma: max(0.5, Double(band * 0.4))).cropped(to: extent)
        guard let filter = CIFilter(name: "CIBlendWithMask") else { return nil }
        let clear = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0))
            .cropped(to: extent)
        filter.setValue(input, forKey: kCIInputImageKey)
        filter.setValue(clear, forKey: kCIInputBackgroundImageKey)
        filter.setValue(mask, forKey: kCIInputMaskImageKey)
        guard let output = filter.outputImage?.cropped(to: extent) else { return nil }
        let context = CIContext(options: [.cacheIntermediates: false])
        guard let cg = context.createCGImage(output, from: extent) else { return nil }
        return NSImage(cgImage: cg, size: image.size)
    }
}

extension NSColor {
    convenience init?(hex: String) {
        let s = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard s.count == 6, let v = Int(s, radix: 16) else { return nil }
        self.init(red: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255,
                  blue: CGFloat(v & 255) / 255, alpha: 1)
    }
}

/// Edits one inserted effect.
struct ClipEffectSheet: View {
    let model: ExportModel
    let captions: CaptionsModel?
    let effect: ClipEffect
    let onSave: ((ClipEffect) -> Void)?
    let applyCaptionDefaults: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ClipEffect
    @State private var sounds: [SETrack] = []

    init(
        model: ExportModel, captions: CaptionsModel?, effect: ClipEffect,
        onSave: ((ClipEffect) -> Void)? = nil, applyCaptionDefaults: Bool = true
    ) {
        self.model = model
        self.captions = captions
        self.effect = effect
        self.onSave = onSave
        self.applyCaptionDefaults = applyCaptionDefaults
        _draft = State(initialValue: effect)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("エフェクト").font(.headline)
            HStack {
                Text("画像: \(URL(fileURLWithPath: draft.imagePath).lastPathComponent)")
                Spacer()
                Button("画像を選択…") { chooseImage() }
            }
            HStack {
                Picker("SEグループ", selection: $draft.soundGroup) {
                    Text("グループ無し").tag(String?.none)
                    ForEach(SELibrary.groups(sounds), id: \.self) { Text($0).tag(Optional($0)) }
                }
                Picker("SE", selection: $draft.soundID) {
                    Text("無し").tag(String?.none)
                    ForEach(filteredSounds, id: \.id) { Text($0.title).tag(Optional($0.id)) }
                }
            }
            HStack {
                Text("SE秒数+"); TextField("秒", value: $draft.extraSeconds, format: .number).frame(width: 50)
                Text("秒")
            }
            Text("テキスト").font(.caption)
            TextEditor(text: $draft.text).frame(height: 70)
            HStack {
                TextField("背景色", text: $draft.backgroundColor)
                TextField("上部グラデーション", text: $draft.backgroundGradientTop)
                Text("透明度"); TextField("", value: $draft.backgroundOpacity, format: .number).frame(width: 50)
            }
            HStack {
                Toggle("ドロップシャドウ", isOn: $draft.shadowEnabled)
                TextField("影の色", text: $draft.shadowColor)
                Text("影の透明度"); TextField("", value: $draft.shadowOpacity, format: .number).frame(width: 50)
            }
            HStack {
                Text("影の距離")
                TextField(
                    "", value: Binding(
                        get: { draft.shadowDistance ?? EffectRenderer.defaultShadowDistance },
                        set: { draft.shadowDistance = max(0, $0) }), format: .number
                )
                .frame(width: 50)
                .accessibilityLabel("影の距離")
                Text("影のぼかし")
                TextField(
                    "", value: Binding(
                        get: { draft.shadowBlur ?? EffectRenderer.defaultShadowBlur },
                        set: { draft.shadowBlur = max(0, $0) }), format: .number
                )
                .frame(width: 50)
                .accessibilityLabel("影のぼかし")
            }
            HStack {
                TextField("font-family", text: $draft.fontFamily)
                TextField("font-size", value: $draft.fontSize, format: .number).frame(width: 55)
            }
            HStack {
                TextField("文字色", text: $draft.fontColor)
                TextField("縁の色", text: $draft.borderColor)
                Picker("揃え", selection: $draft.textAlignment) {
                    Text("左").tag("left"); Text("中央").tag("center"); Text("右").tag("right")
                }.frame(width: 120)
            }
            HStack { Text("余白"); TextField("", value: $draft.padding, format: .number).frame(width: 55) }
            Picker("アニメーション", selection: Binding(get: { draft.animation }, set: { draft.animation = $0 })) {
                ForEach(EffectAnimation.allCases) { Text($0.label).tag($0) }
            }
            Picker("表示位置", selection: Binding(get: { draft.positionMode }, set: { draft.positionMode = $0 })) {
                ForEach(CaptionStyleOptions.modes) { Text($0.label).tag($0.mode) }
            }.pickerStyle(.segmented)
            HStack {
                Text("横 px"); TextField("", value: $draft.offsetX, format: .number).frame(width: 55)
                Text("縦 px"); TextField("", value: $draft.offsetY, format: .number).frame(width: 55)
                Button("位置をリセット") { draft.positionMode = .center; draft.offsetX = 0; draft.offsetY = 0 }
            }
            HStack {
                Spacer()
                Button("閉じる") { save(); dismiss() }
            }
        }
        .padding(16).frame(width: 520)
        .onChange(of: draft) { _, changed in save(changed) }
        .onDisappear { save() }
        .onAppear {
            if applyCaptionDefaults, let style = captions?.captions?.plan.style {
                if draft.fontFamily == "HiraginoSans-W6" { draft.fontFamily = style.fontName }
                if draft.fontSize == 82.9558 { draft.fontSize = style.fontSize }
            }
            if let root = SELibrary.root(near: Bundle.main.bundleURL) {
                sounds = SELibrary.load(in: root).sounds
            }
        }
    }

    private var filteredSounds: [SETrack] {
        guard let group = draft.soundGroup else { return sounds }
        return sounds.filter { $0.group == group }
    }

    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        draft.imagePath = url.path(percentEncoded: false)
    }

    private func save(_ effect: ClipEffect? = nil) {
        let chosen = effect ?? draft
        if let onSave { onSave(chosen) } else { model.updateEffect(chosen) }
    }
}
