import AppKit
import SwiftUI
import TranscriptCore

/// The movie's audio as a waveform and a spectrogram on one time axis, following the playhead
/// (user, 2026-12-13). The main window's strip answers "where is the sound", so this window answers
/// "which sound, and when" without leaving playback.
///
/// The two strips never share rows: the waveform gets the top band, the spectrogram the next, and
/// the time axis a band of its own, so the spectrum's bottom edge cannot cover the waveform (user,
/// 2026-12-13). How much audio is shown is set by columns per second, not by the movie's length:
/// the same setting shows the same seconds in a 21-second clip and in a 46-minute delivery (user,
/// 2026-12-13).
struct SpectrumWindow: View {
    @Bindable var session: PlaybackSession
    @State private var measured: AudioSpectrogram.Result?
    /// The column's loudness, measured once: the waveform's envelope must not sum 64 bands per
    /// pixel on every draw.
    @State private var envelope: [Float] = []
    /// The loudest band of every column, measured in the same pass: the waveform's outline, which
    /// shows a transient above the mean body (user, 2026-12-13).
    @State private var peaks: [Float] = []
    @State private var rendered = Rendered()
    @State private var failed = false
    @State private var lastWidth: CGFloat = 1
    /// Where the view starts when it does not follow the playhead, in seconds.
    @State private var windowStart: Double = 0
    /// The display's resolution: points of the window per second of audio.
    @AppStorage("TranscriptViewer.spectrumColumnsPerSecond") private var columnsPerSecond = 24.0
    @AppStorage("TranscriptViewer.spectrumFollowsPlayhead") private var follows = true

    static let minimumColumnsPerSecond = 2.0
    /// The top of the zoom: 100 columns a second still stretched one measurement over several
    /// points once the window was wide (user, 2026-12-13: the maximum resolution was too low).
    static let maximumColumnsPerSecond = 200.0
    /// The axis band is reserved before the strips share the rest, so its labels are never clipped.
    static let axisHeight: CGFloat = 16
    /// The rows the Y-axis labels own on the left, outside both strips: each strip's unit is on
    /// screen without covering the picture (user, 2026-12-13).
    static let labelWidth: CGFloat = 44
    /// The waveform's share of the rows above the axis. Raised from 0.3 so the filled volume and
    /// its ten-decibel rows have room (user, 2026-12-13: the volume read as a blank line).
    private static let waveformShare: CGFloat = 0.36

    /// One labelled row of a strip's Y axis: where it sits in the strip (0 is its top edge, 1 its
    /// bottom) and what it reads, unit included.
    struct Tick {
        let position: CGFloat
        let label: String
    }

    /// The amplitude the waveform strip draws: full scale at the top, the artifact's own floor at
    /// the bottom. The labels are derived from this, so the scale cannot name a value the strip
    /// does not draw (measured 2026-12-13: the ticks said `0 dBFS` at the top of a -55...-5
    /// window, so every reading was 5 dB out, and three labels over 300 rows named nothing).
    static let waveformRange: ClosedRange<Double> = -60...0

    /// Where `db` sits in the waveform strip, top to bottom: the drawing and the labels share this
    /// one mapping.
    static func waveformPosition(_ db: Double) -> CGFloat {
        let span = waveformRange.upperBound - waveformRange.lowerBound
        let fraction = (waveformRange.upperBound - db) / span
        return CGFloat(min(1, max(0, fraction)))
    }

    /// The waveform's Y axis: a round ten-decibel row from full scale down to the floor. Measured
    /// on a 2 h 49 m delivery, speech sits at -20...-8 dBFS and silence at the floor, so these
    /// rows are where the reading is (user, 2026-12-13).
    static let waveformTicks: [Tick] = stride(
        from: waveformRange.upperBound, through: waveformRange.lowerBound, by: -10
    ).map { db in
        Tick(
            position: waveformPosition(db),
            label: db == waveformRange.upperBound
                ? "\(Int(db)) dBFS" : "\(Int(db))")
    }

    /// The spectrum's Y axis: the octaves of a log-spaced 60 Hz...7 kHz strip, each placed where
    /// the bands put that frequency so the label is beside the row it names (user, 2026-12-13: a
    /// lone 650 Hz was not a scale).
    static let spectrumTicks: [Tick] = [
        Tick(position: 0, label: "7k Hz"),
        Tick(position: frequencyPosition(4_000), label: "4k"),
        Tick(position: frequencyPosition(2_000), label: "2k"),
        Tick(position: frequencyPosition(1_000), label: "1k"),
        Tick(position: frequencyPosition(500), label: "500"),
        Tick(position: frequencyPosition(250), label: "250"),
        Tick(position: frequencyPosition(125), label: "125"),
        Tick(position: 1, label: "60 Hz"),
    ]

    /// Where `hz` sits in a strip, top to bottom: the bands run log-spaced from 60 Hz to 7 kHz and
    /// a low band is drawn at the bottom, the way a spectrogram is read.
    static func frequencyPosition(_ hz: Double) -> CGFloat {
        let low = 60.0
        let high = 7_000.0
        guard hz > low, hz < high else { return hz <= low ? 1 : 0 }
        return CGFloat(1 - log(hz / low) / log(high / low))
    }

    /// The three bands' rows, top down. Each band owns its rows: the waveform cannot reach into
    /// the spectrogram and the spectrogram cannot reach the axis, at any window height (user,
    /// 2026-12-13: the spectrum's lower part covered the waveform).
    struct Bands {
        let waveform: ClosedRange<CGFloat>
        let spectrum: ClosedRange<CGFloat>
        let axis: ClosedRange<CGFloat>
    }

    static func bands(height: CGFloat) -> Bands {
        let total = max(1, height)
        let axis = min(axisHeight, total / 3)
        let plot = max(0, total - axis)
        let split = plot * waveformShare
        return Bands(
            waveform: 0...split, spectrum: split...(split + (plot - split)),
            axis: plot...total)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            controls
            Group {
                if let measured {
                    Canvas { context, size in
                        draw(measured, in: &context, size: size)
                    }
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                let span = visibleSeconds(width: max(1, lastWidth))
                                guard span > 0 else { return }
                                let at = visibleStart(width: max(1, lastWidth), duration: measured.duration)
                                let fraction = value.location.x / max(1, lastWidth)
                                session.seek(to: min(max(at + fraction * span, 0), measured.duration))
                            }
                    )
                    .accessibilityLabel("音声の波形とスペクトラム")
                } else if failed {
                    ContentUnavailableView(
                        "音声を読めません", systemImage: "waveform.slash",
                        description: Text("この動画の音声トラックを読み取れませんでした"))
                } else {
                    ProgressView("音声を解析しています…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .padding(12)
        .frame(minWidth: 520, minHeight: 400)
        .task(id: session.selectedVideo?.movieURL) { await measure() }
    }

    /// The timestamp is on screen for as long as the window is, whether or not the movie plays.
    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(Self.stamp(session.currentSeconds))
                .font(.system(size: 26, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .accessibilityElement()
                .accessibilityLabel("再生位置 \(Self.stamp(session.currentSeconds))")
                .accessibilityValue(Self.stamp(session.currentSeconds))
            Text("/ \(Self.stamp(session.sliderUpperBound))")
                .font(.system(size: 14, design: .monospaced))
                .foregroundStyle(.secondary)
            Spacer()
            Text(session.player.timeControlStatus == .playing ? "再生中" : "停止")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    /// The resolution and the follow switch: both are the user's, and neither reads the movie's
    /// length, so a longer delivery shows more seconds at the same detail.
    private var controls: some View {
        HStack(spacing: 8) {
            Toggle("再生位置に追従", isOn: $follows)
                .toggleStyle(.checkbox)
                .font(.caption)
                .help("再生に合わせて表示をスクロールします。切ると表示位置を固定します")
                .accessibilityLabel("再生位置に追従")
            Spacer()
            Slider(value: zoomSliderValue, in: 0...1)
                .frame(width: 140)
                .accessibilityLabel("スペクトラムの解像度")
                .help("表示する解像度を変えます。動画の長さとは関係ありません")
            Button {
                setColumnsPerSecond(columnsPerSecond / 1.5)
            } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .buttonStyle(.borderless)
            .disabled(columnsPerSecond <= Self.minimumColumnsPerSecond + 0.01)
            .help("粗くします（より長い区間を表示）")
            .accessibilityLabel("解像度を下げる")
            Button {
                setColumnsPerSecond(columnsPerSecond * 1.5)
            } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .buttonStyle(.borderless)
            .disabled(columnsPerSecond >= Self.maximumColumnsPerSecond - 0.01)
            .help("細かくします（より短い区間を表示）")
            .accessibilityLabel("解像度を上げる")
            Text("\(Int(columnsPerSecond.rounded()))/秒")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 56, alignment: .trailing)
                .accessibilityLabel("1秒あたり \(Int(columnsPerSecond.rounded())) 点")
        }
    }

    // MARK: - Scale

    /// The seconds the window shows: its width over the user's resolution. Nothing here reads the
    /// movie's duration, so the same setting shows the same span in a short clip and a long one.
    static func visibleSeconds(width: CGFloat, columnsPerSecond: Double) -> Double {
        Double(max(width, 1)) / max(columnsPerSecond, 1)
    }

    /// The first second on screen: the playhead centred while following, else where the user left
    /// it, clamped into the movie.
    static func visibleStart(
        following: Bool, currentSeconds: Double, windowStart: Double, span: Double, duration: Double
    ) -> Double {
        let shown = min(span, max(duration, 0))
        let wanted = following ? currentSeconds - shown / 2 : windowStart
        return min(max(wanted, 0), max(0, duration - shown))
    }

    private func visibleSeconds(width: CGFloat) -> Double {
        min(Self.visibleSeconds(width: width, columnsPerSecond: columnsPerSecond),
            max(measured?.duration ?? 0, 0.001))
    }

    private func visibleStart(width: CGFloat, duration: Double) -> Double {
        Self.visibleStart(
            following: follows, currentSeconds: session.currentSeconds, windowStart: windowStart,
            span: visibleSeconds(width: width), duration: duration)
    }

    private var zoomSliderValue: Binding<Double> {
        Binding(
            get: {
                let low = log(Self.minimumColumnsPerSecond)
                let high = log(Self.maximumColumnsPerSecond)
                return (log(min(max(columnsPerSecond, Self.minimumColumnsPerSecond),
                    Self.maximumColumnsPerSecond)) - low) / (high - low)
            },
            set: { value in
                let low = log(Self.minimumColumnsPerSecond)
                let high = log(Self.maximumColumnsPerSecond)
                setColumnsPerSecond(exp(low + min(max(value, 0), 1) * (high - low)))
            })
    }

    private func setColumnsPerSecond(_ value: Double) {
        guard value.isFinite else { return }
        // The view keeps the second it is looking at, so a zoom does not jump the playhead away.
        windowStart = visibleStart(width: max(1, lastWidth), duration: measured?.duration ?? 0)
        columnsPerSecond = min(
            max(value, Self.minimumColumnsPerSecond), Self.maximumColumnsPerSecond)
    }

    // MARK: - Drawing

    private func draw(
        _ measured: AudioSpectrogram.Result, in context: inout GraphicsContext, size: CGSize
    ) {
        // The left gutter belongs to the Y-axis labels, so neither strip's picture is covered by
        // its own scale (user, 2026-12-13).
        let plotWidth = max(1, size.width - Self.labelWidth)
        lastWidth = plotWidth
        let duration = max(0.001, measured.duration)
        let span = visibleSeconds(width: plotWidth)
        let start = visibleStart(width: plotWidth, duration: duration)
        let pointsPerSecond = Double(plotWidth) / span
        let left = Self.labelWidth

        // Three bands that cannot overlap: waveform, spectrogram, axis.
        let bands = Self.bands(height: size.height)
        let waveHeight = bands.waveform.upperBound
        let spectrogramTop = bands.spectrum.lowerBound
        let spectrogramHeight = bands.spectrum.upperBound - bands.spectrum.lowerBound

        // The waveform: one point per point of the shown span, and the loudest column behind each
        // point, so a transient survives when the whole movie is on screen (user, 2026-12-13).
        // Two readings per point: the mean level as a filled area rising from the strip's floor,
        // and the loudest band as a line above it. A mirrored waveform in decibels was a slab that
        // hid its own shape (measured 2026-12-13: the strip read as one green block), while a
        // level curve reads as a value against the dBFS rows.
        var means: [CGFloat] = []
        var peaksAt: [CGFloat] = []
        means.reserveCapacity(Int(plotWidth))
        peaksAt.reserveCapacity(Int(plotWidth))
        for x in 0..<Int(plotWidth) {
            let lower = measured.column(at: start + Double(x) / pointsPerSecond)
            let next = measured.column(at: start + Double(x + 1) / pointsPerSecond)
            var mean = -100.0
            var loudest = -100.0
            let last = min(max(next, lower + 1), envelope.count)
            if lower < last {
                for column in lower..<last {
                    mean = max(mean, Double(envelope[column]))
                    loudest = max(loudest, Double(peaks[column]))
                }
            }
            means.append(CGFloat(Double(Self.waveformPosition(mean))) * waveHeight)
            peaksAt.append(CGFloat(Double(Self.waveformPosition(loudest))) * waveHeight)
        }
        var body = Path()
        body.move(to: CGPoint(x: left, y: waveHeight))
        for (index, y) in means.enumerated() {
            body.addLine(to: CGPoint(x: left + CGFloat(index) + 0.5, y: y))
        }
        body.addLine(to: CGPoint(x: left + plotWidth, y: waveHeight))
        body.closeSubpath()
        context.fill(body, with: .color(.green.opacity(0.45)))
        var outline = Path()
        for (index, y) in peaksAt.enumerated() {
            let point = CGPoint(x: left + CGFloat(index) + 0.5, y: y)
            if index == 0 { outline.move(to: point) } else { outline.addLine(to: point) }
        }
        context.stroke(outline, with: .color(.green.opacity(0.95)), lineWidth: 1)

        // The spectrogram: the shown span, one pixel column per point, drawn from the measured
        // columns so zooming shows the stored detail rather than inventing more. Only the visible
        // span is rendered, and only when it changes: a whole-movie image is 478 MB at 64 bands
        // and stalled the window (measured 2026-12-13).
        let pixelHeight = max(32, Int(spectrogramHeight))
        let key = Self.renderedKey(
            start: start, span: span, width: plotWidth, height: pixelHeight)
        if rendered.key != key {
            rendered.key = key
            rendered.image = Self.image(
                measured, start: start, span: span, width: Int(plotWidth), height: pixelHeight)
        }
        if let image = rendered.image {
            context.draw(
                Image(decorative: image, scale: 1),
                in: CGRect(x: left, y: spectrogramTop, width: plotWidth, height: spectrogramHeight))
        }

        // A separator on the boundary, so the two strips never read as one block.
        context.fill(
            Path(CGRect(x: left, y: spectrogramTop - 0.5, width: plotWidth, height: 1)),
            with: .color(.white.opacity(0.35)))

        // Each strip's Y axis, with its unit: dBFS for the waveform, Hz for the spectrum. The
        // labels are drawn on every frame, not only while the user hovers (user, 2026-12-13).
        Self.drawAxis(
            Self.waveformTicks, top: 0, height: waveHeight, left: left, width: plotWidth,
            in: &context)
        Self.drawAxis(
            Self.spectrumTicks, top: spectrogramTop, height: spectrogramHeight, left: left,
            width: plotWidth, in: &context)

        // The axis band: ticks and labels for the seconds on screen, anchored inwards at the edges
        // so the window's own edge does not cut them.
        let axisTop = bands.axis.lowerBound
        let step = Self.tickStep(span)
        var seconds = (start / step).rounded(.down) * step
        while seconds <= start + span {
            let x = left + CGFloat((seconds - start) * pointsPerSecond)
            if x >= left - 1 && x <= left + plotWidth + 1 {
                var tick = Path()
                tick.move(to: CGPoint(x: x, y: axisTop))
                tick.addLine(to: CGPoint(x: x, y: axisTop + 4))
                context.stroke(tick, with: .color(.secondary), lineWidth: 1)
                let anchor: UnitPoint =
                    x < left + 1 ? .leading : (x > left + plotWidth - 1 ? .trailing : .center)
                context.draw(
                    Text(VideoDurations.label(seconds)).font(.system(size: 10)).foregroundColor(
                        .secondary),
                    at: CGPoint(x: x, y: axisTop + 9), anchor: anchor)
            }
            seconds += step
        }
        // The time axis names its unit once, in the gutter, so the seconds stay short.
        context.draw(
            Text("秒").font(.system(size: 9)).foregroundColor(.secondary),
            at: CGPoint(x: left - 4, y: axisTop + 9), anchor: .trailing)

        // The playhead crosses both strips, with its own timestamp beside it.
        let playX = left + CGFloat((session.currentSeconds - start) * pointsPerSecond)
        if playX >= left && playX <= left + plotWidth {
            var playhead = Path()
            playhead.move(to: CGPoint(x: playX, y: 0))
            playhead.addLine(to: CGPoint(x: playX, y: axisTop))
            context.stroke(playhead, with: .color(.orange), lineWidth: 1.5)
            context.draw(
                Text(Self.stamp(session.currentSeconds))
                    .font(.system(size: 11, design: .monospaced)).foregroundColor(.orange),
                at: CGPoint(x: min(max(playX, left + 40), left + plotWidth - 40), y: 10),
                anchor: .center)
        }
    }

    /// One strip's Y axis: a short rule and its label in the gutter, top to bottom.
    ///
    /// The ends are inset by half a line: a label on a strip's own edge was clipped by the window
    /// above and sat on the separator below (measured 2026-12-13: `0 dBFS` read as `0 dBFS` cut in
    /// half, and `7k Hz` crossed the line).
    static func drawAxis(
        _ ticks: [Tick], top: CGFloat, height: CGFloat, left: CGFloat, width: CGFloat,
        in context: inout GraphicsContext
    ) {
        let inset: CGFloat = 6
        for tick in ticks {
            let y = min(max(top + tick.position * height, top + inset), top + height - inset)
            // A guide across the strip: a value is read off the picture at the row its label
            // names, instead of being estimated from a label alone (user, 2026-12-13).
            var guide = Path()
            guide.move(to: CGPoint(x: left, y: y))
            guide.addLine(to: CGPoint(x: left + width, y: y))
            context.stroke(guide, with: .color(.white.opacity(0.12)), lineWidth: 1)
            var rule = Path()
            rule.move(to: CGPoint(x: left - 3, y: y))
            rule.addLine(to: CGPoint(x: left, y: y))
            context.stroke(rule, with: .color(.secondary), lineWidth: 1)
            context.draw(
                Text(tick.label).font(.system(size: 9)).foregroundColor(.secondary),
                at: CGPoint(x: left - 5, y: y), anchor: .trailing)
        }
    }

    private func measure() async {
        measured = nil
        envelope = []
        peaks = []
        rendered.key = ""
        rendered.image = nil
        failed = false
        windowStart = 0
        guard let movie = session.selectedVideo?.movieURL else {
            failed = true
            return
        }
        guard let result = await AudioSpectrogram.measure(of: movie) else {
            failed = true
            return
        }
        // The envelope is the loudness of every column and the peak its loudest band, both
        // summed off the main thread: a 2 h 49 m delivery is 2 M columns of 128 bands (measured
        // 2026-12-13). They are ready before the window draws, because the drawing reads them
        // column by column.
        let measuredColumns = await Task.detached {
            (
                (0..<result.columns).map { result.loudness(column: $0) },
                (0..<result.columns).map { result.peak(column: $0) }
            )
        }.value
        envelope = measuredColumns.0
        peaks = measuredColumns.1
        measured = result
    }

    /// `1:02:03.456`: the playhead's timestamp, to the millisecond.
    static func stamp(_ seconds: Double) -> String {
        let total = max(0, Int((seconds.isFinite ? seconds : 0) * 1000))
        let hours = total / 3_600_000
        let minutes = total / 60_000 % 60
        let whole = total / 1000 % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d.%03d", hours, minutes, whole, total % 1000)
            : String(format: "%02d:%02d.%03d", minutes, whole, total % 1000)
    }

    /// A round step near a tenth of the shown span, so the labels stay apart at any resolution.
    static func tickStep(_ span: Double) -> Double {
        let wanted = max(0.001, span / 10)
        for step in [0.05, 0.1, 0.25, 0.5, 1.0, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1_800, 3_600]
        where step >= wanted {
            return step
        }
        return 7_200
    }

    /// The image the window is showing, and the span and size it was made for: drawing it again
    /// for the same span would rebuild hundreds of thousands of pixels on every playhead step.
    ///
    /// A reference type on purpose: the cache is filled inside the Canvas drawing, and writing
    /// `@State` there is a state change during a view update (measured 2026-12-13: the canvas
    /// then drew nothing and the window stayed blank).
    final class Rendered {
        var key = ""
        var image: CGImage?
    }

    /// What the rendered image depends on: the span and the size, to a point.
    static func renderedKey(start: Double, span: Double, width: CGFloat, height: Int) -> String {
        // Whole measured columns and whole points: a playhead step that moves neither does not
        // rebuild the image.
        "\(Int((start * 100).rounded()))|\(Int((span * 100).rounded()))|"
            + "\(max(1, Int(width)))|\\(height)"
    }

    /// The spectrogram of `measured`'s whole length, one pixel column per measured column.
    static func image(_ measured: AudioSpectrogram.Result) -> CGImage? {
        guard measured.columns > 0, measured.bands > 0 else { return nil }
        return image(
            measured, start: 0, span: measured.duration, width: measured.columns,
            height: max(32, measured.bands * 6))
    }

    /// The spectrogram as one image of `span` seconds from `start`: each pixel column takes the
    /// loudest measured column behind it, so a transient survives any zoom.
    ///
    /// The pixels are written into a buffer rather than filled one by one: `CGContext.fill` per
    /// band of every column is what made a zoomed window crawl (measured 2026-12-13).
    static func image(
        _ measured: AudioSpectrogram.Result, start: Double, span: Double, width: Int, height: Int
    ) -> CGImage? {
        guard width > 0, height > 0, span > 0, measured.columns > 0, measured.bands > 0 else {
            return nil
        }
        let palette = (0..<256).map { index -> (UInt8, UInt8, UInt8) in
            let parts = heat(Double(index) / 255).components ?? [0, 0, 0]
            func byte(_ value: CGFloat) -> UInt8 {
                UInt8(min(255, max(0, (value * 255).rounded())))
            }
            return (byte(parts[0]), byte(parts[1]), byte(parts[2]))
        }
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        let bandHeight = Double(height) / Double(measured.bands)
        pixels.withUnsafeMutableBufferPointer { buffer in
            for x in 0..<width {
                let lower = measured.column(at: start + Double(x) / Double(width) * span)
                let next = measured.column(
                    at: start + Double(x + 1) / Double(width) * span)
                let last = min(max(next, lower + 1), measured.columns)
                for band in 0..<measured.bands {
                    var level: Float = -100
                    for column in lower..<last {
                        level = max(level, measured.level(column: column, band: band))
                    }
                    let index = Int(
                        (min(1, max(0, (Double(level) + 90) / 90)) * 255).rounded())
                    let colour = palette[index]
                    // A low band sits at the bottom, the way a spectrogram is read.
                    let top = height - Int((Double(band) + 1) * bandHeight)
                    let bottom = height - Int(Double(band) * bandHeight)
                    for row in max(0, top)..<min(height, max(bottom, top + 1)) {
                        let at = (row * width + x) * 4
                        buffer[at] = colour.0
                        buffer[at + 1] = colour.1
                        buffer[at + 2] = colour.2
                    }
                }
            }
        }
        guard
            let provider = CGDataProvider(data: Data(pixels) as CFData),
            let made = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false,
                intent: .defaultIntent)
        else { return nil }
        return made
    }

    /// Black through blue, green and yellow to white: loud reads bright.
    static func heat(_ fraction: Double) -> CGColor {
        let value = min(1, max(0, fraction))
        let stops: [(Double, Double, Double)] = [
            (0, 0, 0), (0, 0, 1), (0, 1, 1), (1, 1, 0), (1, 1, 1),
        ]
        let scaled = value * Double(stops.count - 1)
        let index = min(stops.count - 2, Int(scaled))
        let t = scaled - Double(index)
        let from = stops[index]
        let to = stops[index + 1]
        return CGColor(
            red: from.0 + (to.0 - from.0) * t, green: from.1 + (to.1 - from.1) * t,
            blue: from.2 + (to.2 - from.2) * t, alpha: 1)
    }
}
