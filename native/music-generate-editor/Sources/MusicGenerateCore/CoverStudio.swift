import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Draws an album cover from the song's own words, when no picture is to hand and no image model
/// is installed. It is a poster: a colour field taken from the title, the title set large, and the
/// style line beneath it. Nothing here pretends to be a diffusion model — the file it writes is
/// the same PNG a picture would be, so the export and the library treat both alike.
public enum CoverStudio {
    public struct Palette: Sendable {
        public var top: (Double, Double, Double)
        public var bottom: (Double, Double, Double)
        public var ink: (Double, Double, Double)

        /// A palette picked from the title's own letters, so one song always looks the same.
        public static func forTitle(_ title: String) -> Palette {
            var hash: UInt64 = 1_469_598_103_934_665_603
            for byte in title.utf8 {
                hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
            }
            let hue = Double(hash % 360) / 360
            let other = (hue + 0.12).truncatingRemainder(dividingBy: 1)
            return Palette(
                top: hsb(hue, 0.55, 0.30),
                bottom: hsb(other, 0.65, 0.10),
                ink: (0.98, 0.98, 0.96))
        }

        private static func hsb(_ h: Double, _ s: Double, _ v: Double) -> (Double, Double, Double) {
            let i = Int(h * 6)
            let f = h * 6 - Double(i)
            let p = v * (1 - s)
            let q = v * (1 - f * s)
            let t = v * (1 - (1 - f) * s)
            switch i % 6 {
            case 0: return (v, t, p)
            case 1: return (q, v, p)
            case 2: return (p, v, t)
            case 3: return (p, q, v)
            case 4: return (t, p, v)
            default: return (v, p, q)
            }
        }
    }

    /// How the caption sits on the picture. Fifteen named layouts, each a combination of four
    /// decisions (where the words sit, how they are aligned, what marks the corner, whether a
    /// frame closes the picture), which is what the named layouts differ by.
    public struct Layout: Hashable, Sendable, Identifiable {
        public var id: String
        public var label: String
        /// Vertical centre of the caption block, 0 at the bottom of the picture.
        public var captionY: Double
        /// leading, centre or trailing.
        public var alignment: Alignment
        public var accent: Accent
        public var border: Bool
        public var upperTitle: Bool

        public enum Alignment: Sendable { case leading, centre, trailing }
        public enum Accent: Sendable { case none, bar, rule, corner, block }

        public static let all: [Layout] = [
            Layout(
                id: "classic", label: "Classic", captionY: 0.22, alignment: .leading,
                accent: .rule, border: false, upperTitle: false),
            Layout(
                id: "band", label: "Band", captionY: 0.14, alignment: .centre,
                accent: .bar, border: false, upperTitle: true),
            Layout(
                id: "frame", label: "Frame", captionY: 0.30, alignment: .centre,
                accent: .none, border: true, upperTitle: false),
            Layout(
                id: "poster", label: "Poster", captionY: 0.40, alignment: .leading,
                accent: .block, border: false, upperTitle: true),
            Layout(
                id: "cassette", label: "Cassette", captionY: 0.20, alignment: .leading,
                accent: .corner, border: true, upperTitle: true),
            Layout(
                id: "record", label: "Record", captionY: 0.10, alignment: .centre,
                accent: .none, border: false, upperTitle: false),
            Layout(
                id: "neon", label: "Neon", captionY: 0.34, alignment: .centre,
                accent: .bar, border: false, upperTitle: true),
            Layout(
                id: "mono", label: "Mono", captionY: 0.44, alignment: .leading,
                accent: .rule, border: true, upperTitle: false),
            Layout(
                id: "stripe", label: "Stripe", captionY: 0.26, alignment: .trailing,
                accent: .bar, border: false, upperTitle: true),
            Layout(
                id: "grid", label: "Grid", captionY: 0.36, alignment: .leading,
                accent: .corner, border: false, upperTitle: false),
            Layout(
                id: "ticket", label: "Ticket", captionY: 0.18, alignment: .centre,
                accent: .corner, border: true, upperTitle: false),
            Layout(
                id: "minimal", label: "Minimal", captionY: 0.12, alignment: .leading,
                accent: .none, border: false, upperTitle: false),
            Layout(
                id: "tower", label: "Tower", captionY: 0.52, alignment: .centre,
                accent: .rule, border: false, upperTitle: true),
            Layout(
                id: "split", label: "Split", captionY: 0.28, alignment: .trailing,
                accent: .block, border: false, upperTitle: false),
            Layout(
                id: "stamp", label: "Stamp", captionY: 0.16, alignment: .trailing,
                accent: .corner, border: true, upperTitle: true),
        ]

        public static var classic: Layout { all[0] }

        public static func named(_ id: String) -> Layout {
            all.first { $0.id == id } ?? classic
        }
    }

    /// The bundled families, all of them on every Mac, so a cover draws the same anywhere.
    public enum Face: String, CaseIterable, Sendable, Identifiable {
        case grotesk = "HelveticaNeue-Bold"
        case avenir = "AvenirNext-Bold"
        case georgia = "Georgia-Bold"
        case menlo = "Menlo-Bold"
        case futura = "Futura-Medium"
        case optima = "Optima-Bold"
        case times = "TimesNewRomanPS-BoldMT"
        case rounded = "ArialRoundedMTBold"

        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .grotesk: "Grotesk"
            case .avenir: "Avenir"
            case .georgia: "Georgia"
            case .menlo: "Menlo"
            case .futura: "Futura"
            case .optima: "Optima"
            case .times: "Times"
            case .rounded: "Rounded"
            }
        }
    }

    /// The words on the cover: the song, who made it, and the year.
    public struct Caption: Sendable {
        public var title: String
        public var artist: String
        public var year: String
        public var line: String

        public init(title: String, artist: String = "", year: String = "", line: String = "") {
            self.title = title
            self.artist = artist
            self.year = year
            self.line = line
        }
    }

    /// The words a song puts on its cover: its title, who it is by, the year and the style line.
    /// Without a caption only the colour field is drawn, which is the studio's "no caption" view.
    public static func caption(
        for title: String, artist: String, createdAt: Date, line: String, withCaption: Bool = true
    ) -> Caption {
        guard withCaption else { return Caption(title: "") }
        let year = Calendar.current.component(.year, from: createdAt)
        return Caption(title: title, artist: artist, year: String(year), line: line)
    }

    /// Writes a square PNG of `size` points into `url`.
    public static func write(
        title: String, subtitle: String, palette: Palette, size: Int = 1400, to url: URL
    ) throws {
        try write(
            Caption(title: title, line: subtitle), layout: .classic, face: .grotesk,
            palette: palette, size: size, to: url)
    }

    /// Draws the cover: colour field, the caption in `layout`, set in `face`. The studio shows
    /// this image; writing a file is the same drawing handed to PNG.
    public static func image(
        _ caption: Caption, layout: Layout, face: Face, palette: Palette, size: Int = 1400
    ) throws -> CGImage {
        let width = max(64, size)
        guard
            let context = CGContext(
                data: nil, width: width, height: width, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw CocoaError(.fileWriteUnknown) }

        let side = Double(width)
        let ink = CGColor(
            red: palette.ink.0, green: palette.ink.1, blue: palette.ink.2, alpha: 1)
        // The colour field: a vertical wash with a soft band of light behind the words.
        let colors =
            [
                CGColor(red: palette.top.0, green: palette.top.1, blue: palette.top.2, alpha: 1),
                CGColor(
                    red: palette.bottom.0, green: palette.bottom.1, blue: palette.bottom.2, alpha: 1
                ),
            ] as CFArray
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])
        {
            context.drawLinearGradient(
                gradient, start: CGPoint(x: 0, y: side), end: CGPoint(x: 0, y: 0), options: [])
        }
        context.setFillColor(
            CGColor(red: palette.ink.0, green: palette.ink.1, blue: palette.ink.2, alpha: 0.06))
        context.fillEllipse(
            in: CGRect(x: side * 0.18, y: side * 0.30, width: side * 0.9, height: side * 0.9))

        let margin = side * 0.09
        let frame = CGRect(
            x: margin, y: margin, width: side - margin * 2, height: side - margin * 2)
        if layout.border {
            context.setStrokeColor(ink)
            context.setLineWidth(max(1, side * 0.004))
            context.stroke(frame.insetBy(dx: side * 0.02, dy: side * 0.02))
        }

        // The words: the title over as many lines as it needs, then who made it and when. The
        // block is kept inside the frame so a bordered design never cuts its own title.
        let alignment = layout.alignment
        let titleText = layout.upperTitle ? caption.title.uppercased() : caption.title
        let titleSize = side * (caption.title.count > 26 ? 0.072 : 0.100)
        let pad = layout.border ? side * 0.06 : 0
        // Core Text fills a rect from its top down, so the block is grown upward from the line
        // where the design puts it and stopped at the frame.
        let bottom = min(side * layout.captionY, frame.maxY - pad - side * 0.22)
        let titleRect = CGRect(
            x: frame.minX + pad, y: bottom, width: frame.width - pad * 2,
            height: min(side * 0.30, frame.maxY - pad - bottom))
        accent(
            layout, in: accentFrame(layout, title: titleRect, side: side), side: side,
            ink: ink, context: context)
        draw(
            titleText, in: titleRect, size: titleSize, face: face, context: context,
            color: palette.ink, align: alignment)
        var line = titleRect.minY - side * 0.045
        let credit = [caption.artist, caption.year].filter { !$0.isEmpty }.joined(separator: " · ")
        if !credit.isEmpty {
            draw(
                credit.uppercased(),
                in: CGRect(
                    x: titleRect.minX, y: line, width: titleRect.width, height: side * 0.05),
                size: side * 0.026, face: face, context: context,
                color: (palette.ink.0, palette.ink.1, palette.ink.2), align: alignment)
            line -= side * 0.035
        }
        if !caption.line.isEmpty {
            draw(
                caption.line.uppercased(),
                in: CGRect(
                    x: titleRect.minX, y: line, width: titleRect.width, height: side * 0.05),
                size: side * 0.021, face: face, context: context,
                color: (palette.ink.0, palette.ink.1, palette.ink.2), align: alignment)
        }

        guard let image = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
        return image
    }

    /// Writes the cover `image` draws into `url` as a square PNG.
    public static func write(
        _ caption: Caption, layout: Layout, face: Face, palette: Palette, size: Int = 1400,
        to url: URL
    ) throws {
        let image = try image(caption, layout: layout, face: face, palette: palette, size: size)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard
            let destination = CGImageDestinationCreateWithURL(
                url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// The band a design marks itself with, taken from where the words actually landed so an
    /// accent never crosses the title.
    private static func accentFrame(_ layout: Layout, title: CGRect, side: Double) -> CGRect {
        switch layout.accent {
        case .bar:
            let width = side * 0.006
            let x = layout.alignment == .trailing ? title.maxX - width : title.minX
            return CGRect(
                x: x, y: title.minY - side * 0.02, width: width, height: title.height * 0.6)
        case .rule:
            return CGRect(
                x: title.minX, y: title.maxY + side * 0.02, width: title.width * 0.5, height: 0)
        case .corner:
            let size = side * 0.10
            let x = layout.alignment == .trailing ? title.maxX - size : title.minX
            return CGRect(x: x, y: title.maxY - size * 0.1, width: size, height: size)
        case .block:
            return title.insetBy(dx: -side * 0.03, dy: -side * 0.02)
        case .none:
            return .zero
        }
    }

    /// The mark that gives a layout its character: a rule under the words, a bar down the side,
    /// a filled corner or a wash behind them.
    private static func accent(
        _ layout: Layout, in rect: CGRect, side: Double, ink: CGColor, context: CGContext
    ) {
        switch layout.accent {
        case .none:
            break
        case .bar, .corner:
            context.setFillColor(ink)
            context.fill(rect)
        case .rule:
            context.setStrokeColor(ink)
            context.setLineWidth(max(1, side * 0.003))
            context.move(to: CGPoint(x: rect.minX, y: rect.minY))
            context.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            context.strokePath()
        case .block:
            context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.22))
            context.fill(rect)
        }
    }

    /// Sets the text in the rect, wrapping to the width and shrinking until it fits, then aligns
    /// it the way the layout asks.
    private static func draw(
        _ text: String, in rect: CGRect, size: Double, face: Face, context: CGContext,
        color: (Double, Double, Double), align: Layout.Alignment
    ) {
        guard !text.isEmpty else { return }
        let ink = CGColor(red: color.0, green: color.1, blue: color.2, alpha: 1)
        func attributed(_ pointSize: Double) -> NSAttributedString {
            NSAttributedString(
                string: text,
                attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(
                        face.rawValue as CFString, pointSize, nil),
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): ink,
                ])
        }
        var pointSize = size
        while pointSize > 8 {
            let framesetter = CTFramesetterCreateWithAttributedString(attributed(pointSize))
            let fitted = CTFramesetterSuggestFrameSizeWithConstraints(
                framesetter, CFRange(location: 0, length: 0), nil,
                CGSize(width: rect.width, height: .greatestFiniteMagnitude), nil)
            if fitted.height <= rect.height { break }
            pointSize -= 2
        }
        let framesetter = CTFramesetterCreateWithAttributedString(attributed(pointSize))
        let path = CGPath(rect: rect, transform: nil)
        let frame = CTFramesetterCreateFrame(
            framesetter, CFRange(location: 0, length: 0), path, nil)
        context.saveGState()
        // Core Text lays text out on the baseline in a flipped frame; the alignment is applied by
        // moving the frame, since a CTFrame has no alignment of its own.
        let width = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter, CFRange(location: 0, length: 0), nil,
            CGSize(width: rect.width, height: .greatestFiniteMagnitude), nil
        ).width
        let shift: CGFloat
        switch align {
        case .leading: shift = 0
        case .centre: shift = (rect.width - min(width, rect.width)) / 2
        case .trailing: shift = max(0, rect.width - min(width, rect.width))
        }
        context.translateBy(x: shift, y: 0)
        CTFrameDraw(frame, context)
        context.restoreGState()
    }
}
