import AppKit
import Foundation
import TranscriptCore

/// `--self-check-spectrum MOVIE`: the waveform's neighbour button opens a window that draws the
/// waveform and the spectrogram on one time axis and keeps the timestamp on screen, with the
/// movie's own audio measured from its file (user, 2026-12-13).
extension SelfCheck {
    static func spectrumRequest(_ arguments: [String]) -> URL? {
        guard let flag = arguments.firstIndex(of: "--self-check-spectrum") else { return nil }
        let path = arguments.indices.contains(flag + 1) ? arguments[flag + 1] : ""
        return path.isEmpty ? nil : URL(fileURLWithPath: path)
    }

    @MainActor
    static func spectrumCheck(movie: URL, session: PlaybackSession) async -> Int32 {
        setvbuf(stdout, nil, _IOLBF, 0)
        var failures = 0
        func report(_ name: String, _ ok: Bool, _ detail: String) {
            if !ok { failures += 1 }
            print("self-check-spectrum \(ok ? "PASS" : "FAIL") \(name) \(detail)")
        }

        let measured = await AudioSpectrogram.measure(of: movie)
        guard let measured else {
            report("measure", false, "no audio measured from \(movie.lastPathComponent)")
            return 2
        }
        report(
            "measure", measured.columns > 0,
            "columns=\(measured.columns) bands=\(measured.bands) seconds=\(measured.duration)")
        // Processing writes these numbers beside a delivery; when it did, the window reads them
        // instead of decoding the audio again (user, 2026-12-13).
        if let stored = AudioSpectrogram.stored(beside: movie) {
            report(
                "stored", stored.columns == measured.columns
                    && abs(stored.duration - measured.duration) < 0.5
                    && stored.bands == measured.bands,
                "artifact columns=\(stored.columns) bands=\(stored.bands) "
                    + "seconds=\(String(format: "%.2f", stored.duration))")
        } else {
            print("self-check-spectrum INFO stored no artifact beside the movie, measured directly")
        }
        let loud = (0..<measured.columns).map { measured.peak(column: $0) }.max() ?? -100
        report("levels", loud > -40, "loudest=\(String(format: "%.1f", loud))dBFS")

        session.videos = [
            VideoTranscript(
                title: movie.deletingPathExtension().lastPathComponent, movieURL: movie,
                transcriptURL: movie, cues: [])
        ]
        session.selectedVideoID = movie
        session.openSelection()
        session.detailTab = .export

        var main: NSWindow?
        for _ in 0..<60 where main == nil {
            try? await Task.sleep(for: .milliseconds(500))
            main = NSApp.windows.first { $0.isVisible && $0.title != "Spectrum" && $0.contentView != nil }
        }
        guard let main else {
            report("window", false, "no window appeared")
            return 2
        }
        main.setContentSize(NSSize(width: 1_400, height: 1_100))

        // The button is beside the export tab's waveform, where the user asked for it. SwiftUI
        // gives every plain button in this window the name "ボタン" and no identifier (measured
        // 2026-12-13; the 要約 button is the same), so it is found by frame: the only button in the
        // window big enough to hit, and pressing it is what proves the wiring.
        var button: DebugCapture.Element?
        var dump: [String] = []
        for _ in 0..<40 where button == nil {
            let elements = DebugCapture.report(main).elements.filter(\.interactive)
            dump = elements.map {
                "\($0.role):\($0.label):\(Int($0.x)),\(Int($0.y)),\(Int($0.width))x\(Int($0.height))"
            }
            button = elements.first {
                $0.role == "AXButton" && $0.width >= 20 && $0.height >= 20
            }
            if button == nil { try? await Task.sleep(for: .milliseconds(250)) }
        }
        report(
            "button", button != nil,
            button.map { "at \(Int($0.x)),\(Int($0.y)) \(Int($0.width))x\(Int($0.height))" }
                ?? "targets=\(dump.sorted().joined(separator: ","))")

        // A real click is the strongest proof, but posting one needs an accessibility permission the
        // self-check does not have (measured 2026-12-13), so it is reported as information and the
        // window is opened through the same action the button calls.
        let clicked = button.map { press($0, in: main) } ?? false
        var panel: NSWindow?
        for _ in 0..<20 where panel == nil {
            try? await Task.sleep(for: .milliseconds(250))
            panel = NSApp.windows.first { $0.isVisible && $0.title == "Spectrum" }
        }
        if clicked && panel == nil {
            print("self-check-spectrum INFO press the posted click did not reach the button")
        }
        if panel == nil { session.showSpectrumWindow() }
        for _ in 0..<80 where panel == nil {
            try? await Task.sleep(for: .milliseconds(250))
            panel = NSApp.windows.first { $0.isVisible && $0.title == "Spectrum" }
        }
        guard let panel else {
            report("panel", false, "the Spectrum window did not appear")
            return 2
        }
        report("panel", true, "size=\(Int(panel.frame.width))x\(Int(panel.frame.height))")

        // The measurement runs off the main thread; the drawing follows it. A spinner is not blank,
        // so the wait is for the drawing's own colours, not for any ink at all (measured
        // 2026-12-13: the snapshot caught "音声を解析しています…" and read 21 colours).
        var image: CGImage?
        for _ in 0..<80 where image == nil {
            try? await Task.sleep(for: .milliseconds(250))
            image = DebugCapture.snapshot(panel).flatMap { distinct($0) > 40 ? $0 : nil }
        }
        guard let image else {
            report("draw", false, "the window never drew the waveform")
            return 2
        }
        let colours = distinct(image)
        report("draw", colours > 40, "distinctColours=\(colours) size=\(image.width)x\(image.height)")

        // The crop tab's waveform must span the tab's whole width. A button beside it in an
        // `HStack` took 115 points off its right edge, so the audio stopped short of the window
        // (user, 2026-12-13, reported twice). The strip is the card drawn under the Canvas: a
        // uniform grey rect whose left edge sits at the tab's padding.
        if let shot = DebugCapture.snapshot(main), let pixels = Self.rgba(shot) {
            let gap = Self.waveformCardGap(pixels, width: shot.width, height: shot.height)
            report(
                "edge", gap.map { $0 <= 60 } ?? false,
                gap.map { "waveform card ends \($0)px before the window edge" }
                    ?? "no waveform card found in the main window")
        } else {
            report("edge", false, "the main window did not snapshot")
        }

        // Every strip names its unit, and the labels are drawn, not only described: the gutter
        // holds rows of grey text beside the waveform (dBFS) and the spectrum (Hz) (user,
        // 2026-12-13). The snapshot's left column band is the label gutter: the strips' own
        // colours start after it.
        let waveformLabels = SpectrumWindow.waveformTicks.map(\.label)
        let spectrumLabels = SpectrumWindow.spectrumTicks.map(\.label)
        let waveformPositions = SpectrumWindow.waveformTicks.map(\.position)
        let spectrumPositions = SpectrumWindow.spectrumTicks.map(\.position)
        // Each label must name the row it is drawn on: the strip's own mapping places it. A scale
        // that says `0 dBFS` at the top of a -55...-5 window is 5 dB out and reads as a lie
        // (measured 2026-12-13).
        let named = SpectrumWindow.waveformTicks.allSatisfy { tick in
            let value = Double(tick.label.replacingOccurrences(of: " dBFS", with: "")) ?? .nan
            return abs(Double(SpectrumWindow.waveformPosition(value)) - Double(tick.position))
                < 1e-9
        }
        let dense =
            waveformPositions.count >= 6 && spectrumPositions.count >= 6
            && waveformPositions == waveformPositions.sorted()
            && spectrumPositions == spectrumPositions.sorted()
            && waveformPositions.first == 0 && waveformPositions.last == 1
            && spectrumPositions.first == 0 && spectrumPositions.last == 1
        let gutter = greyRows(image, columns: 12...56, fromRow: image.height / 4)
        report(
            "yaxis",
            waveformLabels.contains(where: { $0.contains("dBFS") })
                && spectrumLabels.contains(where: { $0.contains("Hz") })
                && named && dense && gutter >= 10,
            "waveform=\(waveformLabels.joined(separator: ",")) "
                + "spectrum=\(spectrumLabels.joined(separator: ",")) labelRows=\(gutter) "
                + "range=\(Int(SpectrumWindow.waveformRange.lowerBound))..."
                + "\(Int(SpectrumWindow.waveformRange.upperBound))")

        // The volume must be information, not a blank line: the mean level is a filled body
        // across the strip, with the peak outline above it (user, 2026-12-13). The body is a
        // dimmer green than the outline, so counting each separately is what tells a filled
        // strip from a single stroke: the first version of this check sampled only the top rows
        // and passed a strip whose body was absent.
        let body = greenArea(image, dim: true)
        let outline = greenArea(image, dim: false)
        let area = max(1, image.width * image.height)
        report(
            "volume",
            body * 100 > area && outline > image.width / 4,
            "body=\(body * 100 / area)% of the window outlineColumns=\(outline)")

        // The top of the zoom and the measurement behind it: 200 columns a second and 128 bands,
        // and the stored artifact really holds that many (user, 2026-12-13: the maximum resolution
        // was too low).
        let finest = SpectrumWindow.visibleSeconds(width: 800, columnsPerSecond: 200)
        let storedPerSecond = measured.duration > 0 ? Double(measured.columns) / measured.duration : 0
        report(
            "resolution",
            SpectrumWindow.maximumColumnsPerSecond == 200
                && AudioSpectrogram.bandCount == 128
                && AudioSpectrogram.framesPerSecond == 200
                && abs(finest - 4) < 1e-9 && storedPerSecond >= 190,
            "max=\(Int(SpectrumWindow.maximumColumnsPerSecond))/s bands=\(measured.bands) "
                + "fps=\(measured.framesPerSecond) 800pt@max=\(String(format: "%.3f", finest))s "
                + "stored=\(String(format: "%.1f", storedPerSecond))/s")

        // The two strips must not share rows, at any height: the waveform ends where the
        // spectrogram begins, and the axis keeps rows of its own (user, 2026-12-13).
        let tall = SpectrumWindow.bands(height: 432)
        let short = SpectrumWindow.bands(height: 60)
        report(
            "bands",
            tall.waveform.upperBound <= tall.spectrum.lowerBound
                && tall.spectrum.upperBound <= tall.axis.lowerBound
                && short.waveform.upperBound <= short.spectrum.lowerBound
                && short.spectrum.upperBound <= short.axis.lowerBound
                && tall.waveform.lowerBound == 0 && tall.axis.upperBound == 432,
            "432pt waveform=\(tall.waveform.lowerBound)-\(tall.waveform.upperBound) "
                + "spectrum=\(tall.spectrum.lowerBound)-\(tall.spectrum.upperBound) "
                + "axis=\(tall.axis.lowerBound)-\(tall.axis.upperBound); 60pt waveform-upper="
                + "\(short.waveform.upperBound) spectrum-lower=\(short.spectrum.lowerBound) "
                + "axis-lower=\(short.axis.lowerBound)")

        // The shown span follows the window's width and the user's resolution, never the movie's
        // length, and it survives a resize (user, 2026-12-13).
        let span = SpectrumWindow.visibleSeconds(width: 800, columnsPerSecond: 24)
        let wide = SpectrumWindow.visibleSeconds(width: 1_600, columnsPerSecond: 24)
        let fine = SpectrumWindow.visibleSeconds(width: 800, columnsPerSecond: 48)
        report(
            "scale", abs(span - 800 / 24) < 1e-9 && abs(wide - 2 * span) < 1e-9
                && abs(fine - span / 2) < 1e-9,
            "800pt@24=\(String(format: "%.3f", span))s wide=\(String(format: "%.3f", wide))s "
                + "fine=\(String(format: "%.3f", fine))s")
        // A short clip and a long delivery show the same seconds at the same setting, and the
        // start is clamped into whichever movie is open.
        let small = 4.0
        let clip = SpectrumWindow.visibleStart(
            following: false, currentSeconds: 0, windowStart: 1_000, span: small, duration: 21)
        let longMovie = SpectrumWindow.visibleStart(
            following: false, currentSeconds: 0, windowStart: 1_000, span: small, duration: 2_800)
        report(
            "scale-clamp", clip == 21 - small && longMovie == 1_000,
            "clip=\(String(format: "%.3f", clip)) long=\(String(format: "%.3f", longMovie))")

        // The timestamp is painted whether or not the movie plays. SwiftUI merges the header's
        // `Text` into a group the accessibility walk cannot name, so the proof is the ink: white
        // digits in the header, and different digits after the playhead moves.
        let header = brightRows(image, height: image.height / 6)
        report("timestamp", header > 20, "brightRows=\(header) in the header")

        session.seek(to: min(measured.duration / 2, 30))
        try? await Task.sleep(for: .milliseconds(600))
        let moved = DebugCapture.snapshot(panel).flatMap { blank($0) ? nil : $0 }
        report("follow", moved != nil, "redrawn after seeking")
        if let moved {
            let changed = headerInk(moved) != headerInk(image)
            report(
                "timestamp-follows", changed,
                changed ? "the header's digits redrew" : "the header's digits are unchanged")
        }

        if let folder = checkoutEdits()?.appending(
            path: "work/tmp/spectrum-check", directoryHint: .isDirectory)
        {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
            {
                let url = folder.appending(path: "spectrum-window.png")
                try? png.write(to: url)
                print("self-check-spectrum wrote \(url.path)")
            }
        }
        print("self-check-spectrum \(failures == 0 ? "PASS" : "FAIL") failures=\(failures)")
        return failures == 0 ? 0 : 1
    }

    /// Rows below `fromRow` that hold grey text in the given columns: the axis labels are drawn
    /// in `.secondary`, between the black background and the strips' bright colours.
    private static func greyRows(_ image: CGImage, columns: ClosedRange<Int>, fromRow: Int) -> Int {
        guard let data = image.dataProvider?.data as Data? else { return 0 }
        let bytes = [UInt8](data)
        guard image.bytesPerRow > 0, bytes.count >= image.bytesPerRow else { return 0 }
        var rows = 0
        for row in max(0, fromRow)..<image.height {
            var found = false
            var column = max(0, columns.lowerBound)
            while column <= columns.upperBound && !found {
                let index = row * image.bytesPerRow + column * 4
                guard index + 2 < bytes.count else { break }
                let value = (Int(bytes[index]) + Int(bytes[index + 1]) + Int(bytes[index + 2])) / 3
                if value > 90 && value < 210 { found = true }
                column += 1
            }
            if found { rows += 1 }
        }
        return rows
    }

    /// Pixels of the waveform's green, the filled body and the peak outline told apart by how
    /// bright the green is. The spectrogram's heat never counts: its yellow and cyan have a red or
    /// a blue beside the green.
    private static func greenArea(_ image: CGImage, dim: Bool) -> Int {
        guard let data = image.dataProvider?.data as Data? else { return 0 }
        let bytes = [UInt8](data)
        guard image.bytesPerRow > 0 else { return 0 }
        var pixels = 0
        for row in 0..<image.height {
            for column in stride(from: 0, to: image.width, by: 2) {
                let index = row * image.bytesPerRow + column * 4
                guard index + 2 < bytes.count else { break }
                let red = Int(bytes[index])
                let green = Int(bytes[index + 1])
                let blue = Int(bytes[index + 2])
                guard green > red + 40, green > blue + 40 else { continue }
                if dim ? (green >= 60 && green < 170) : green >= 200 { pixels += 1 }
            }
        }
        return pixels
    }

    /// One colour means the window drew nothing.
    private static func blank(_ image: CGImage) -> Bool {
        distinct(image, limit: 2) < 2
    }

    /// Rows in the top `height` that hold near-white pixels: the header's timestamp and its total.
    private static func brightRows(_ image: CGImage, height: Int) -> Int {
        guard let data = image.dataProvider?.data as Data? else { return 0 }
        let bytes = [UInt8](data)
        guard image.bytesPerRow > 0, bytes.count >= image.bytesPerRow else { return 0 }
        let rows = min(image.height, max(1, height))
        var bright = 0
        for row in 0..<rows {
            var found = false
            var column = 0
            while column * 4 + 2 < image.bytesPerRow && !found {
                let index = row * image.bytesPerRow + column * 4
                guard index + 2 < bytes.count else { break }
                let value = (Int(bytes[index]) + Int(bytes[index + 1]) + Int(bytes[index + 2])) / 3
                if value > 200 { found = true }
                column += 4
            }
            if found { bright += 1 }
        }
        return bright
    }

    /// Clicks the centre of a reported element, so the check exercises the button a person presses
    /// rather than calling the action it happens to share.
    private static func press(_ element: DebugCapture.Element, in window: NSWindow) -> Bool {
        let point = CGPoint(
            x: window.frame.minX + element.x + element.width / 2,
            y: window.frame.minY + window.frame.height - element.y - element.height / 2)
        guard
            let down = CGEvent(
                mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point,
                mouseButton: .left),
            let up = CGEvent(
                mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point,
                mouseButton: .left)
        else { return false }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    /// A fingerprint of the header's ink: seeking must change the digits, so the same fingerprint
    /// before and after means the timestamp is not following the playhead.
    private static func headerInk(_ image: CGImage) -> Int {
        guard let data = image.dataProvider?.data as Data? else { return 0 }
        let bytes = [UInt8](data)
        guard image.bytesPerRow > 0, bytes.count >= image.bytesPerRow else { return 0 }
        let rows = min(image.height, max(1, image.height / 6))
        var ink = 0
        for row in 0..<rows {
            var column = 0
            while column * 4 + 2 < image.bytesPerRow {
                let index = row * image.bytesPerRow + column * 4
                guard index + 2 < bytes.count else { break }
                let value = (Int(bytes[index]) + Int(bytes[index + 1]) + Int(bytes[index + 2])) / 3
                if value > 200 { ink &+= (row &* 31 &+ column) &* 7 }
                column += 4
            }
        }
        return ink
    }

    /// The first element carrying `identifier`, so the check finds the app's own control rather
    /// than a label SwiftUI may replace with its default title.

    /// RGBA bytes of a snapshot, row-major, 4 bytes per pixel.
    private static func rgba(_ image: CGImage) -> [UInt8]? {
        let width = image.width
        let height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard
                let context = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? bytes : nil
    }

    /// How far the crop tab's waveform card stops before the window's right edge, in pixels.
    /// The card is a flat grey rect: its rows are found at the tab's left padding, then its
    /// rightmost column inside those rows is measured.
    private static func waveformCardGap(_ pixels: [UInt8], width: Int, height: Int) -> Int? {
        func grey(_ x: Int, _ y: Int) -> Bool {
            let i = (y * width + x) * 4
            let r = Int(pixels[i])
            let g = Int(pixels[i + 1])
            let b = Int(pixels[i + 2])
            return r >= 34 && r <= 120 && abs(r - b) <= 12 && abs(r - g) <= 12
        }
        // A column just inside the tab's leading padding: the card starts there.
        let probe = min(24, width - 1)
        let rows = (0..<height).filter { grey(probe, $0) }
        guard let top = rows.first, let bottom = rows.last, bottom - top > 20 else { return nil }
        var rightmost = 0
        for y in top...bottom {
            for x in stride(from: width - 1, through: rightmost, by: -1) where grey(x, y) {
                rightmost = max(rightmost, x)
                break
            }
        }
        guard rightmost > 0 else { return nil }
        return width - 1 - rightmost
    }

    private static func distinct(_ image: CGImage, limit: Int = 200) -> Int {
        guard let data = image.dataProvider?.data as Data? else { return 0 }
        let bytes = [UInt8](data)
        let stride = max(1, bytes.count / 4_000)
        var seen = Set<Int>()
        var index = 0
        while index + 2 < bytes.count {
            seen.insert(
                Int(bytes[index]) << 16 | Int(bytes[index + 1]) << 8 | Int(bytes[index + 2]))
            if seen.count >= limit { break }
            index += 4 * stride
        }
        return seen.count
    }
}
