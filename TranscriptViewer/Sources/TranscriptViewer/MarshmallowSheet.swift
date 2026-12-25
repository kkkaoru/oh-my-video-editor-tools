import AppKit
import CaptionRender
import SwiftUI
import UniformTypeIdentifiers

/// Per clip-range marshmallow card window: display controls and the existing image/text layout
/// controls together, so a range's card is managed from its own icon (user, 2026-12-25).
struct MarshmallowSheet: View {
    let model: ExportModel
    let captions: CaptionsModel
    @State private var range: ExportRange
    @Environment(\.dismiss) private var dismiss

    init(model: ExportModel, captions: CaptionsModel, range: ExportRange) {
        self.model = model
        self.captions = captions
        _range = State(initialValue: range)
    }

    var body: some View {
        @Bindable var live = captions
        VStack(alignment: .leading, spacing: 10) {
            Text("マシュマロ画像").font(.headline)
            HStack(spacing: 16) {
                Toggle(
                    "表示",
                    isOn: Binding(
                        get: { range.showsMarshmallow },
                        set: { on in
                            update {
                                $0.showsMarshmallow = on
                                if on { $0.showsCaptionsInMarshmallow = true }
                            }
                        })
                )
                .toggleStyle(.checkbox)
                .help("この区間でマシュマロ画像を表示します")
            }
            HStack(spacing: 8) {
                Text("開始")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(
                    "秒",
                    value: Binding(
                        get: { range.marshmallowStartSeconds ?? 0 },
                        set: { value in
                            let clamped = min(
                                max(value.isFinite ? value : 0, 0), max(0, range.duration))
                            update {
                                $0.marshmallowStartSeconds = clamped < 0.005 ? nil : clamped
                            }
                        }),
                    format: .number.precision(.fractionLength(0...1))
                )
                .frame(width: 52)
                .font(.caption.monospacedDigit())
                .accessibilityLabel("マシュマロ表示開始秒数")
                Stepper(
                    "",
                    value: Binding(
                        get: { range.marshmallowStartSeconds ?? 0 },
                        set: { value in
                            let clamped = min(max(value, 0), max(0, range.duration))
                            update {
                                $0.marshmallowStartSeconds = clamped < 0.005 ? nil : clamped
                            }
                        }),
                    in: 0...max(0, range.duration),
                    step: 0.5
                )
                .labelsHidden()
                Text("秒")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("表示時間")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(
                    "秒",
                    value: Binding(
                        get: { range.marshmallowDurationSeconds ?? 0 },
                        set: { value in
                            let clamped = min(
                                max(value.isFinite ? value : 0, 0), max(0, range.duration))
                            update {
                                $0.marshmallowDurationSeconds =
                                    clamped < 0.005 ? nil : clamped
                            }
                        }),
                    format: .number.precision(.fractionLength(0...1))
                )
                .frame(width: 52)
                .font(.caption.monospacedDigit())
                .accessibilityLabel("マシュマロ表示時間（秒）")
                Stepper(
                    "",
                    value: Binding(
                        get: { range.marshmallowDurationSeconds ?? 0 },
                        set: { value in
                            let clamped = min(max(value, 0), max(0, range.duration))
                            update {
                                $0.marshmallowDurationSeconds =
                                    clamped < 0.005 ? nil : clamped
                            }
                        }),
                    in: 0...max(0, range.duration),
                    step: 0.5
                )
                .labelsHidden()
                Text("秒")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .disabled(!range.showsMarshmallow)
            .help("区間の先頭からの表示開始秒数と表示時間です（既定 0 秒 / 0 秒。表示時間 0 は区間の最後まで表示）")
            Divider()
            Text("位置（動画ごとに保存）").font(.subheadline)
            Picker(
                "位置",
                selection: Binding(
                    get: { live.marshmallowPositionMode },
                    set: { live.marshmallowPositionMode = $0 })
            ) {
                ForEach(CaptionStyleOptions.modes) { choice in
                    Text(choice.label).tag(choice.mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("マシュマロの位置")
            HStack {
                ForEach(CaptionStyleOptions.nudges) { nudge in
                    Button {
                        live.nudgeMarshmallow(x: nudge.x, y: nudge.y)
                    } label: {
                        Image(systemName: nudge.symbol)
                    }
                    .accessibilityLabel(
                        nudge.label.replacingOccurrences(of: "字幕", with: "マシュマロ"))
                    .help(nudge.label.replacingOccurrences(of: "字幕", with: "マシュマロ"))
                }
            }
            HStack {
                Text("横 px")
                TextField(
                    "横 px",
                    value: Binding(
                        get: { live.marshmallowOffsetX },
                        set: { live.marshmallowOffsetX = $0 }), format: .number
                )
                .labelsHidden()
                .frame(width: 72)
                .accessibilityLabel("マシュマロの横のずらし（ピクセル、右が正）")
                Text("縦 px")
                TextField(
                    "縦 px",
                    value: Binding(
                        get: { live.marshmallowOffsetY },
                        set: { live.marshmallowOffsetY = $0 }), format: .number
                )
                .labelsHidden()
                .frame(width: 72)
                .accessibilityLabel("マシュマロの縦のずらし（ピクセル、下が正）")
                Spacer()
                Button("位置をリセット") { live.resetMarshmallowPosition() }
                    .accessibilityLabel("マシュマロの位置をリセット")
            }
            Text("セーフゾーン（マシュマロの余白、動画ごとに保存）")
                .font(.subheadline)
            Toggle("左右を連動", isOn: $live.linksSafeSides)
                .accessibilityLabel("マシュマロのセーフゾーンの左右を同じ値にする")
            safeStepper("左", \.left)
            safeStepper("右", \.right)
            safeStepper("上", \.top, of: "高さ")
            safeStepper("下", \.bottom, of: "高さ")
            Divider()
            Text("マシュマロ画像の生成・微調整").font(.subheadline)
            HStack(spacing: 8) {
                Button("スクリーンショットからOCR生成…", systemImage: "doc.viewfinder") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.image]
                    panel.canChooseDirectories = false
                    panel.allowsMultipleSelection = false
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    let rate = live.captions?.plan.rate ?? 30
                    let intervals = model.marshmallowIntervals(rate: rate)
                    live.generateMarshmallow(screenshot: url, intervals: intervals)
                }
                .disabled(live.generatingMarshmallow)
                Spacer()
                Button("テキスト・レイアウトで再生成", systemImage: "arrow.clockwise") {
                    let rate = live.captions?.plan.rate ?? 30
                    let intervals = model.marshmallowIntervals(rate: rate)
                    live.generateMarshmallow(screenshot: nil, intervals: intervals)
                }
                .disabled(
                    live.generatingMarshmallow
                        || live.marshmallowText.trimmingCharacters(in: .whitespacesAndNewlines)
                            .isEmpty
                )
            }
            Text("本文（改行・空行を保持）")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: $live.marshmallowText)
                .font(.body)
                .frame(width: 420, height: 120)
            HStack(spacing: 12) {
                Text(String(format: "文字サイズ比 %.3f", live.marshmallowTextShare))
                    .font(.caption.monospacedDigit())
                    .frame(width: 120, alignment: .leading)
                Slider(value: $live.marshmallowTextShare, in: 0.025...0.065)
            }
            HStack(spacing: 12) {
                Text(String(format: "行間 %.2f", live.marshmallowSpacing))
                    .font(.caption.monospacedDigit())
                    .frame(width: 120, alignment: .leading)
                Slider(value: $live.marshmallowSpacing, in: 1.2...2.6)
            }
            HStack(spacing: 12) {
                Text(String(format: "左右余白比 %.3f", live.marshmallowTextInset))
                    .font(.caption.monospacedDigit())
                    .frame(width: 120, alignment: .leading)
                Slider(value: $live.marshmallowTextInset, in: 0.03...0.15)
            }
            HStack {
                Spacer()
                Button("閉じる") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 470)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { syncMarshmallow() }
    }

    private func update(_ change: (inout ExportRange) -> Void) {
        var changed = range
        change(&changed)
        range = changed
        model.update(changed)
        syncMarshmallow()
    }

    private func syncMarshmallow() {
        model.syncMarshmallow(captions: captions)
    }

    private func safeSide(
        _ keyPath: WritableKeyPath<CaptionsModel.SafePercents, Double>
    ) -> Binding<Double> {
        Binding(
            get: { captions.marshmallowSafe[keyPath: keyPath] },
            set: { value in
                var changed = captions.marshmallowSafe
                let clamped = min(max(value.isFinite ? value : 0, 0), CaptionEdits.safeZoneLimit)
                changed[keyPath: keyPath] = clamped
                if captions.linksSafeSides, keyPath == \.left || keyPath == \.right {
                    changed.left = clamped
                    changed.right = clamped
                }
                captions.setMarshmallowSafe(changed)
            })
    }

    private func safeStepper(
        _ side: String, _ keyPath: WritableKeyPath<CaptionsModel.SafePercents, Double>,
        of length: String = "幅"
    ) -> some View {
        LabeledContent(side) {
            HStack {
                Slider(value: safeSide(keyPath), in: 0...CaptionEdits.safeZoneLimit, step: 0.5)
                    .accessibilityLabel("マシュマロのセーフゾーンの\(side)（\(length)に対する割合）")
                TextField(
                    "%", value: safeSide(keyPath),
                    format: .number.precision(.fractionLength(0...1))
                )
                .frame(width: 56)
                .accessibilityLabel("マシュマロのセーフゾーンの\(side)（%、数値）")
            }
        }
    }
}
