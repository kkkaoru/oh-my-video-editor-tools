import MusicGenerateCore
import SwiftUI

/// The multitrack timeline: one row per lane, clips drawn at their place on a shared ruler.
/// Clicking the ruler or a clip moves the playhead; clips can be dragged, and the lane header
/// carries mute, solo, level and the channel strip.
struct TimelineView: View {
    @Bindable var model: AppModel
    let project: Project

    // The selection lives in the model so the menu's keys act on the same clip.
    private var selectedLane: UUID? {
        get { model.selectedLaneID }
        nonmutating set { model.selectedLaneID = newValue }
    }

    private var selectedClip: UUID? {
        get { model.selectedClipID }
        nonmutating set { model.selectedClipID = newValue }
    }
    @State private var pixelsPerSecond: Double = 22
    /// How tall a lane is drawn; kept between launches.
    @AppStorage("timelineLaneHeight") private var laneHeight: Double = 54
    @State private var dragging: (lane: UUID, clip: UUID, origin: Double)?
    /// Peaks per clip file, read once and kept, so scrolling does not re-read audio.
    @State private var peaks: [String: [Double]] = [:]

    private var arrangement: Arrangement { project.arrangement }
    private var duration: Double { max(8, arrangement.duration + 2) }
    /// The hues a lane can take, with the name each is offered under.
    private static let laneHues: [Double] = [0, 0.08, 0.15, 0.33, 0.55, 0.75]
    private static let laneColourNames = ["Red", "Orange", "Yellow", "Green", "Blue", "Purple"]

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            ScrollView([.horizontal], showsIndicators: true) {
                HStack(alignment: .top, spacing: 0) {
                    laneHeaders
                    Divider()
                    canvas
                }
            }
            Divider()
            editor
        }
        .background(Color(nsColor: .textBackgroundColor))
        .onAppear {
            model.timelinePlayer.arrangement = arrangement
            model.timelinePlayer.loopRange = arrangement.loopRange
        }
        .onChange(of: arrangement) { _, fresh in
            model.timelinePlayer.arrangement = fresh
            model.timelinePlayer.loopRange = fresh.loopRange
        }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        // Two rows: the transport and the tools on the first, the view controls on the second, so a
        // narrow window squeezes nothing out of sight.
        VStack(spacing: 4) {
            transportRow
            viewRow
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.03))
    }

    private var transportRow: some View {
        HStack(spacing: 10) {
            Button {
                model.toggleTimelinePlayback()
            } label: {
                Image(systemName: model.timelinePlayer.isPlaying ? "pause.fill" : "play.fill")
            }
            .buttonStyle(.borderless)
            .help(Loc.t("Play the mix"))
            .accessibilityLabel(Loc.t("Play the mix"))
            .keyboardShortcut(.space, modifiers: [.option])

            Button {
                model.timelinePlayer.rewind()
            } label: {
                Image(systemName: "backward.end.fill")
            }
            .buttonStyle(.borderless)
            .help(Loc.t("Back to the start of the mix"))
            .accessibilityLabel(Loc.t("Back to the start of the mix"))

            Button {
                model.timelinePlayer.stop()
            } label: {
                Image(systemName: "stop.fill")
            }
            .buttonStyle(.borderless)
            .help(Loc.t("Stop the mix and go back to the start"))
            .accessibilityLabel(Loc.t("Stop the mix and go back to the start"))

            Text(model.timelinePlayer.timeText)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .frame(width: 62, alignment: .trailing)

            Slider(
                value: Binding(
                    get: { model.timelinePlayer.position },
                    set: { model.timelinePlayer.seek(to: $0) }
                ),
                in: 0...max(0.1, model.timelinePlayer.duration)
            )
            .controlSize(.small)
            .frame(width: 160)

            Toggle(
                isOn: Binding(
                    get: { model.timelinePlayer.loop }, set: { model.timelinePlayer.loop = $0 })
            ) {
                Image(systemName: "repeat")
            }
            .toggleStyle(.button)
            .buttonStyle(.borderless)

            Toggle(
                isOn: Binding(
                    get: { arrangement.grid > 0 },
                    set: { on in
                        model.mutateArrangement {
                            $0.grid = on ? 15 / max(30, project.score.tempoBPM) : 0
                        }
                    })
            ) {
                Image(systemName: "magnet")
            }
            .toggleStyle(.button)
            .buttonStyle(.borderless)
            .help("Snap edits to the beat grid")

            Divider().frame(height: 14)

            Button {
                model.addLane(name: "Lane \(arrangement.lanes.count + 1)")
            } label: {
                Label("Lane", systemImage: "plus.rectangle.on.rectangle")
            }
            .help("Add an empty lane")

            Menu {
                Button("From disk…") { importAudio() }
                if !librarySongs.isEmpty {
                    Divider()
                    ForEach(librarySongs) { song in
                        Button(song.title) { addFromLibrary(song) }
                    }
                }
            } label: {
                Label("Clip", systemImage: "waveform.badge.plus")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(arrangement.lanes.isEmpty)
            .help("Put a file or another song on the selected lane at the playhead")

            Button {
                model.separateStems()
            } label: {
                Label("Stems", systemImage: "square.split.2x2")
            }
            .disabled(project.audioFile == nil || model.activity.isBusy)
            .help("Split the song into vocals, drums, bass and other lanes with Demucs")

            Spacer()

            // Master meter: the peak of the rendered mix under the playhead.
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.12))
                    Capsule()
                        .fill(model.timelinePlayer.level > 0.98 ? Color.red : Color.green)
                        .frame(width: geometry.size.width * model.timelinePlayer.level)
                }
            }
            .frame(width: 60, height: 5)
            .help("Master level")
        }
    }

    private var viewRow: some View {
        HStack(spacing: 10) {
            Text(String(format: "%.1f s · %d lanes", arrangement.duration, arrangement.lanes.count))
                .font(.system(size: 10))
                .foregroundStyle(A11y.secondary)

            Stepper("Zoom", value: $pixelsPerSecond, in: 6...90, step: 4)
                .font(.caption)
            Stepper(value: $laneHeight, in: 34...120, step: 10) {
                Text(Loc.t("Height")).font(.caption)
            }
            .help("How tall a lane is drawn")
            Button("Fit") {
                // Fit the whole arrangement in the window; the lanes take about 900 points.
                pixelsPerSecond = max(6, min(90, 900 / max(1, arrangement.duration)))
            }
            .font(.caption)
            .help("Zoom so the whole arrangement fits")
            if arrangement.loopEnd > arrangement.loopStart + 0.01 {
                Button {
                    model.eraseSelectedRange()
                } label: {
                    Label(
                        String(
                            format: Loc.t("Erase %@ s"),
                            String(format: "%.2f", arrangement.loopEnd - arrangement.loopStart)),
                        systemImage: "scissors")
                }
                .font(.caption)
                .help(Loc.t("Delete the range across every lane and close the gap"))
            }
            if !model.clipTrash.isEmpty {
                Button {
                    model.restoreTrashedClips()
                } label: {
                    Label(
                        "\(Loc.t("Put back")) \(model.clipTrash.count)",
                        systemImage: "arrow.uturn.backward")
                }
                .font(.caption)
                .help("Put the deleted clips back where they were")
            }
            Spacer()
        }
    }

    // MARK: Lanes

    private var laneHeaders: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 22)
            ForEach(arrangement.lanes) { lane in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Menu {
                            ForEach(Array(Self.laneHues.enumerated()), id: \.offset) { index, hue in
                                Button {
                                    model.updateLane(lane.id) { $0.hue = hue }
                                } label: {
                                    Image(systemName: "circle.fill").foregroundStyle(
                                        Color(hue: hue, saturation: 0.6, brightness: 0.9))
                                    Text(Loc.t(Self.laneColourNames[index]))
                                }
                            }
                        } label: {
                            Circle()
                                .fill(Color(hue: lane.hue, saturation: 0.6, brightness: 0.9))
                                .frame(width: 7, height: 7)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .frame(width: 9)
                        .help("Pick this lane's colour")
                        .accessibilityLabel(Loc.t("Pick this lane's colour"))
                        // The lane's own name, editable where it is read: typing is coalesced
                        // into one undo step by AppModel.update.
                        TextField(
                            "Lane name",
                            text: Binding(
                                get: { lane.name },
                                set: { name in
                                    model.updateLane(lane.id) {
                                        $0.name = name.isEmpty ? "Lane" : name
                                    }
                                }
                            )
                        )
                        .textFieldStyle(.plain)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .frame(maxWidth: 92)
                        .help("Rename this lane")
                        .accessibilityLabel(Loc.t("Lane name"))
                        Spacer()
                        Button {
                            model.updateLane(lane.id) { $0.muted.toggle() }
                        } label: {
                            Image(systemName: lane.muted ? "speaker.slash.fill" : "speaker.wave.2")
                                .font(.caption2)
                        }
                        .buttonStyle(.borderless)
                        .help("Mute this lane")
                        Button {
                            model.updateLane(lane.id) { $0.solo.toggle() }
                        } label: {
                            Text("S").font(.system(size: 9, weight: .bold))
                                .foregroundStyle(lane.solo ? Color.accentColor : A11y.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("Solo this lane")
                        Button {
                            model.removeLane(lane.id)
                        } label: {
                            Image(systemName: "trash").font(.caption2)
                        }
                        .buttonStyle(.borderless)
                        .help("Remove this lane")
                    }
                    Slider(
                        value: Binding(
                            get: { lane.volume },
                            set: { value in model.updateLane(lane.id) { $0.volume = value } }
                        ), in: 0...1.5
                    )
                    .controlSize(.mini)
                    .help("Lane level")
                }
                .padding(.horizontal, 8)
                .frame(width: 176, height: laneHeight, alignment: .leading)
                .background(
                    selectedLane == lane.id ? Color.accentColor.opacity(0.12) : Color.clear
                )
                .contentShape(Rectangle())
                .onTapGesture { selectedLane = lane.id }
                Divider()
            }
        }
    }

    private var canvas: some View {
        ZStack(alignment: .topLeading) {
            if arrangement.loopEnd > arrangement.loopStart {
                Rectangle()
                    .fill(Color.accentColor.opacity(0.10))
                    .frame(width: (arrangement.loopEnd - arrangement.loopStart) * pixelsPerSecond)
                    .offset(x: arrangement.loopStart * pixelsPerSecond)
                    .allowsHitTesting(false)
            }
            VStack(spacing: 0) {
                ruler
                ForEach(arrangement.lanes) { lane in
                    laneRow(lane)
                    Divider()
                }
            }
            // The playhead sits above the lanes so it reads as one line through everything.
            Rectangle()
                .fill(Color.accentColor)
                .frame(width: 1.5, height: 22 + laneHeight * Double(arrangement.lanes.count))
                .offset(x: arrangement.playhead * pixelsPerSecond)
                .allowsHitTesting(false)
        }
        .frame(width: duration * pixelsPerSecond, alignment: .topLeading)
    }

    private var ruler: some View {
        GeometryReader { geometry in
            Canvas { context, size in
                let step = tickStep()
                var seconds = 0.0
                while seconds <= duration {
                    let x = seconds * pixelsPerSecond
                    let tall = seconds.truncatingRemainder(dividingBy: step * 4) < 0.001
                    var line = Path()
                    line.move(to: CGPoint(x: x, y: size.height - (tall ? 12 : 6)))
                    line.addLine(to: CGPoint(x: x, y: size.height))
                    context.stroke(line, with: .color(.secondary.opacity(0.5)), lineWidth: 1)
                    if tall {
                        context.draw(
                            Text(String(format: "%.0f", seconds))
                                .font(.system(size: 8, design: .monospaced))
                                .foregroundStyle(A11y.secondary),
                            at: CGPoint(x: x + 10, y: 7)
                        )
                    }
                    seconds += step
                }
            }
            .contentShape(Rectangle())
            .gesture(
                // A drag on the ruler is the loop region; a click is a seek.
                DragGesture(minimumDistance: 4)
                    .onChanged { value in
                        let from = min(value.startLocation.x, value.location.x) / pixelsPerSecond
                        let to = max(value.startLocation.x, value.location.x) / pixelsPerSecond
                        model.mutateArrangement {
                            $0.loopStart = from
                            $0.loopEnd = to
                        }
                        model.timelinePlayer.loopRange = from...max(from + 0.01, to)
                    }
                    .onEnded { _ in
                        model.timelinePlayer.loop = true
                    }
            )
            .onTapGesture { point in
                let seconds = point.x / pixelsPerSecond
                model.timelinePlayer.seek(to: seconds)
                model.mutateArrangement { $0.playhead = seconds }
            }
            .overlay(alignment: .topTrailing) {
                Text("click to seek").font(.system(size: 8)).foregroundStyle(A11y.secondary)
                    .padding(.trailing, 6).padding(.top, 4)
            }
            .onChange(of: geometry.size) { _, _ in }
        }
        .frame(height: 22)
        .background(Color.primary.opacity(0.04))
    }

    private func tickStep() -> Double {
        // Keep labels about 60 points apart whatever the zoom.
        let candidates = [0.5, 1, 2, 5, 10, 15, 30, 60]
        return candidates.first { $0 * pixelsPerSecond >= 56 } ?? 60
    }

    private func laneRow(_ lane: Lane) -> some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(lane.clips) { clip in
                clipView(clip, lane: lane)
            }
        }
        .frame(height: laneHeight)
        .contentShape(Rectangle())
        .onTapGesture { selectedLane = lane.id }
        .dropDestination(for: URL.self) { urls, _ in
            // Dragging a file from Finder lands it where the drop happened, not at zero.
            guard let url = urls.first(where: { $0.pathExtension != "" }) else { return false }
            selectedLane = lane.id
            model.addClip(url, to: lane.id)
            return true
        }
        .contextMenu {
            Button("Put a clip here…") {
                selectedLane = lane.id
                importAudio()
            }
        }
    }

    /// Where a clip's file lives: inside the bundle, or anywhere for an imported file.
    private func url(of clip: Clip) -> URL {
        clip.file.hasPrefix("/")
            ? URL(fileURLWithPath: clip.file)
            : model.store.bundleURL(for: project.id).appending(path: clip.file)
    }

    private func clipView(_ clip: Clip, lane: Lane) -> some View {
        let width = max(6, (clip.length ?? 4) * pixelsPerSecond)
        let chosen = selectedClip == clip.id
        return ZStack(alignment: .leading) {
            waveform(clip, width: width)
            VStack(alignment: .leading, spacing: 1) {
                Text(clip.file.split(separator: "/").last.map(String.init) ?? clip.file)
                    .font(.system(size: 9, weight: .medium))
                    .lineLimit(1)
                if clip.reversed {
                    Text("reversed").font(.system(size: 8)).foregroundStyle(A11y.secondary)
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 3)
        }
        .padding(.horizontal, 0)
        .frame(width: width, height: laneHeight - 10, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(Color(hue: lane.hue, saturation: 0.45, brightness: 0.75).opacity(0.85))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .stroke(
                    chosen ? Color.accentColor : Color.black.opacity(0.25),
                    lineWidth: chosen ? 2 : 1)
        )
        .overlay(alignment: .topTrailing) {
            // Only on the chosen clip: four tiny buttons on every clip would be noise.
            if chosen {
                HStack(spacing: 3) {
                    clipToggle("M", on: clip.muted) {
                        model.updateClip(clip.id, in: lane.id) { $0.muted.toggle() }
                    }
                    clipToggle("W", on: clip.rate != 1) {
                        model.updateClip(clip.id, in: lane.id) {
                            $0.rate = $0.rate == 1 ? 2 : 1
                        }
                    }
                    Button {
                        model.removeClip(clip.id, from: lane.id)
                        selectedClip = nil
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 7, weight: .bold))
                    }
                    .buttonStyle(.borderless)
                    .help("Delete this clip")
                    .accessibilityLabel(Loc.t("Delete clip"))
                }
                .padding(2)
                .background(.black.opacity(0.35), in: Capsule())
                .padding(2)
            }
        }
        .offset(x: clip.start * pixelsPerSecond, y: 5)
        .onTapGesture {
            selectedClip = clip.id
            selectedLane = lane.id
        }
        .gesture(
            // Without a minimum distance the drag swallows the tap, and a clip can never be
            // selected for trimming.
            DragGesture(minimumDistance: 3)
                .onChanged { value in
                    if dragging?.clip != clip.id {
                        dragging = (lane.id, clip.id, clip.start)
                    }
                    guard let origin = dragging?.origin else { return }
                    var start = max(0, origin + value.translation.width / pixelsPerSecond)
                    if arrangement.grid > 0 {
                        start = (start / arrangement.grid).rounded() * arrangement.grid
                    }
                    model.updateClip(clip.id, in: lane.id) { $0.start = start }
                }
                .onEnded { _ in
                    dragging = nil
                    model.mutateArrangement { $0.playhead = $0.playhead }
                }
        )
        .contextMenu {
            Button("Split at the playhead") {
                model.splitClip(clip.id, in: lane.id, at: arrangement.playhead)
            }
            .disabled(
                arrangement.playhead <= clip.start
                    || arrangement.playhead >= clip.start + (clip.length ?? 0))
            Button("Duplicate") {
                model.duplicateClip(clip.id, in: lane.id)
            }
            Button(clip.muted ? "Unmute" : "Mute") {
                model.updateClip(clip.id, in: lane.id) { $0.muted.toggle() }
            }
            Divider()
            Button("Start at the playhead") {
                model.updateClip(clip.id, in: lane.id) { $0.start = arrangement.playhead }
            }
            Button(clip.reversed ? "Play forwards" : "Reverse") {
                model.updateClip(clip.id, in: lane.id) { $0.reversed.toggle() }
            }
            Divider()
            Button("Delete clip", role: .destructive) {
                model.removeClip(clip.id, from: lane.id)
            }
        }
    }

    // MARK: Clip editor

    @ViewBuilder
    private var editor: some View {
        if let lane = arrangement.lanes.first(where: { $0.id == selectedLane }) {
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(lane.name).font(.caption.weight(.semibold))
                    effects(lane)
                }
                Divider().frame(height: 64)
                if let clip = lane.clips.first(where: { $0.id == selectedClip }) {
                    clipControls(clip, lane: lane)
                } else {
                    Text("Select a clip to trim, fade and pan it")
                        .font(.caption).foregroundStyle(A11y.secondary)
                }
                Spacer()
            }
            .padding(10)
        } else {
            Text("Select a lane")
                .font(.caption).foregroundStyle(A11y.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
        }
    }

    /// The channel strip, in two rows so the eight effects fit above the clip editor.
    private func effects(_ lane: Lane) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text("Pan").font(.system(size: 9)).foregroundStyle(A11y.secondary)
                Slider(
                    value: Binding(
                        get: { lane.pan },
                        set: { value in model.updateLane(lane.id) { $0.pan = value } }
                    ), in: -1...1
                ).controlSize(.mini).frame(width: 70)
                knob("Low", value: lane.effects.lowGain, range: -12...12) { value in
                    model.updateLane(lane.id) { $0.effects.lowGain = value }
                }
                knob("Mid", value: lane.effects.midGain, range: -12...12) { value in
                    model.updateLane(lane.id) { $0.effects.midGain = value }
                }
                knob("High", value: lane.effects.highGain, range: -12...12) { value in
                    model.updateLane(lane.id) { $0.effects.highGain = value }
                }
            }
            HStack(spacing: 6) {
                Text("Cut").font(.system(size: 9)).foregroundStyle(A11y.secondary)
                numberField(lane.effects.lowCutHz, width: 44) { value in
                    model.updateLane(lane.id) { $0.effects.lowCutHz = max(0, value) }
                }
                numberField(lane.effects.highCutHz, width: 50) { value in
                    model.updateLane(lane.id) { $0.effects.highCutHz = max(0, value) }
                }
                knob("Res", value: lane.effects.resonance, range: 0...1) { value in
                    model.updateLane(lane.id) { $0.effects.resonance = value }
                }
            }
            HStack(spacing: 6) {
                Text("Dyn").font(.system(size: 9)).foregroundStyle(A11y.secondary)
                numberField(lane.effects.threshold, width: 40) { value in
                    model.updateLane(lane.id) { $0.effects.threshold = min(0, value) }
                }
                knob("Ratio", value: lane.effects.ratio, range: 1...8) { value in
                    model.updateLane(lane.id) { $0.effects.ratio = value }
                }
                knob("Drv", value: lane.effects.drive, range: 1...6) { value in
                    model.updateLane(lane.id) { $0.effects.drive = value }
                }
            }
            HStack(spacing: 6) {
                knob("Chr", value: lane.effects.chorus, range: 0...1) { value in
                    model.updateLane(lane.id) { $0.effects.chorus = value }
                }
                knob("Dly", value: lane.effects.delay, range: 0...1) { value in
                    model.updateLane(lane.id) { $0.effects.delay = value }
                }
                knob("Rev", value: lane.effects.reverb, range: 0...1) { value in
                    model.updateLane(lane.id) { $0.effects.reverb = value }
                }
                knob("Crush", value: lane.effects.bitcrush, range: 0...64) { value in
                    model.updateLane(lane.id) { $0.effects.bitcrush = value }
                }
            }
        }
    }

    private func knob(
        _ name: String, value: Double, range: ClosedRange<Double>,
        set: @escaping (Double) -> Void
    ) -> some View {
        HStack(spacing: 3) {
            Text(name).font(.system(size: 9)).foregroundStyle(A11y.secondary)
            Slider(
                value: Binding(get: { value }, set: set), in: range
            ).controlSize(.mini).frame(width: 44)
        }
    }

    private func numberField(
        _ value: Double, width: CGFloat, set: @escaping (Double) -> Void
    ) -> some View {
        TextField(
            "", value: Binding(get: { value }, set: set),
            format: .number.precision(.fractionLength(0))
        )
        .frame(width: width)
        .textFieldStyle(.roundedBorder)
        .font(.system(size: 9))
    }

    private func clipControls(_ clip: Clip, lane: Lane) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(clip.file).font(.system(size: 10, design: .monospaced)).lineLimit(1)
            HStack(spacing: 8) {
                labelled("Start") {
                    TextField(
                        "",
                        value: Binding(
                            get: { clip.start },
                            set: { value in
                                model.updateClip(clip.id, in: lane.id) {
                                    $0.start = max(0, value)
                                }
                            }), format: .number.precision(.fractionLength(2))
                    ).frame(width: 58).textFieldStyle(.roundedBorder)
                }
                labelled("Trim") {
                    TextField(
                        "",
                        value: Binding(
                            get: { clip.offset },
                            set: { value in
                                model.updateClip(clip.id, in: lane.id) {
                                    $0.offset = max(0, value)
                                }
                            }), format: .number.precision(.fractionLength(2))
                    ).frame(width: 58).textFieldStyle(.roundedBorder)
                }
                labelled("Length") {
                    TextField(
                        "",
                        value: Binding(
                            get: { clip.length ?? 0 },
                            set: { value in
                                model.updateClip(clip.id, in: lane.id) {
                                    $0.length = value > 0 ? value : nil
                                }
                            }), format: .number.precision(.fractionLength(2))
                    ).frame(width: 58).textFieldStyle(.roundedBorder)
                }
            }
            HStack(spacing: 8) {
                labelled("Fade in") {
                    TextField(
                        "",
                        value: Binding(
                            get: { clip.fadeIn },
                            set: { value in
                                model.updateClip(clip.id, in: lane.id) {
                                    $0.fadeIn = max(0, value)
                                }
                            }), format: .number.precision(.fractionLength(2))
                    ).frame(width: 46).textFieldStyle(.roundedBorder)
                }
                labelled("Fade out") {
                    TextField(
                        "",
                        value: Binding(
                            get: { clip.fadeOut },
                            set: { value in
                                model.updateClip(clip.id, in: lane.id) {
                                    $0.fadeOut = max(0, value)
                                }
                            }), format: .number.precision(.fractionLength(2))
                    ).frame(width: 46).textFieldStyle(.roundedBorder)
                }
                labelled("Gain") {
                    TextField(
                        "",
                        value: Binding(
                            get: { clip.gain },
                            set: { value in
                                model.updateClip(clip.id, in: lane.id) { $0.gain = max(0, value) }
                            }), format: .number.precision(.fractionLength(2))
                    ).frame(width: 46).textFieldStyle(.roundedBorder)
                }
                labelled("Rate") {
                    TextField(
                        "",
                        value: Binding(
                            get: { clip.rate },
                            set: { value in
                                model.updateClip(clip.id, in: lane.id) {
                                    $0.rate = max(0.05, value)
                                }
                            }), format: .number.precision(.fractionLength(3))
                    ).frame(width: 52).textFieldStyle(.roundedBorder)
                }
                Button("Fit tempo") { model.fitClipToTempo(clip.id, in: lane.id) }
                    .help("Guess this clip's tempo and stretch it onto the song's tempo")
                Button("Notes from this lane") { model.transcribeLane(lane.id) }
                    .disabled(model.activity.isBusy || model.muscriptorReady != true)
                    .help("MuScriptor turns this lane into its own track of notes")
            }
        }
    }

    /// The clip's envelope, drawn once per file and clipped to the clip's own width.
    @ViewBuilder
    private func waveform(_ clip: Clip, width: CGFloat) -> some View {
        let file = clip.file
        let shape = peaks[file] ?? []
        Canvas { context, size in
            guard !shape.isEmpty, size.width > 2 else { return }
            let middle = size.height / 2
            let step = size.width / CGFloat(shape.count)
            for (index, peak) in shape.enumerated() {
                let height = max(0.5, CGFloat(peak) * (size.height - 4))
                let rect = CGRect(
                    x: CGFloat(index) * step, y: middle - height / 2, width: max(0.6, step * 0.9),
                    height: height)
                context.fill(Path(rect), with: .color(.black.opacity(0.35)))
            }
        }
        .frame(width: width)
        .allowsHitTesting(false)
        .task(id: file) {
            guard peaks[file] == nil else { return }
            peaks[file] = Waveform.peaks(of: url(of: clip), count: 200)
        }
    }

    private func clipToggle(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 7, weight: .bold))
                .foregroundStyle(on ? Color.accentColor : .white)
        }
        .buttonStyle(.borderless)
    }

    private func labelled<Content: View>(
        _ title: String, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.system(size: 8)).foregroundStyle(A11y.secondary)
            content()
        }
    }

    /// Other songs in the library that have audio, newest first.
    private var librarySongs: [Project] {
        model.projects
            .filter { $0.id != project.id && $0.audioFile != nil && !$0.library.isTrashed }
            .sorted { $0.modifiedAt > $1.modifiedAt }
    }

    private func addFromLibrary(_ song: Project) {
        guard let lane = selectedLane ?? arrangement.lanes.first?.id,
            let audio = model.store.audioURL(for: song)
        else { return }
        model.addClip(audio, to: lane)
    }

    private func importAudio() {
        guard let lane = selectedLane ?? arrangement.lanes.first?.id else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        panel.message = "Choose an audio file for this lane"
        if panel.runModal() == .OK, let url = panel.url { model.addClip(url, to: lane) }
    }
}
