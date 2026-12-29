import SwiftUI
import TranscriptCore

/// Which clip section or group the animation dialog is editing (user, 2026-12-19).
enum ExportSheet: Identifiable {
    case image(ExportRange)
    case animation(ClipAnimationTarget)
    case marshmallow(ExportRange)
    case effect(ClipEffect)

    var id: String {
        switch self {
        case .image(let range): "image-\(range.id)"
        case .animation(let target): "animation-\(target.id)"
        case .marshmallow(let range): "marshmallow-\(range.id)"
        case .effect(let effect): "effect-\(effect.id)"
        }
    }
}

/// Which clip section or group the animation dialog is editing (user, 2026-12-19).
enum ClipAnimationTarget: Identifiable {
    case range(ExportRange)
    case link(LinkedGroup)
    case group

    var id: String {
        switch self {
        case .range(let range): "range-\(range.id)"
        case .link(let link): "link-\(link.id)"
        case .group: "group"
        }
    }
}

/// A seconds field that takes typed input and steps with the mouse, clamped to its range
/// (user, 2026-12-19: the inline values took neither keyboard nor mouse input).
struct AnimationSecondsField: View {
    let title: String
    let limits: ClosedRange<Double>
    let step: Double
    @Binding var value: Double

    var body: some View {
        HStack(spacing: 4) {
            TextField(
                "秒",
                value: Binding(
                    get: { value },
                    set: {
                        value = min(
                            max($0.isFinite ? $0 : value, limits.lowerBound), limits.upperBound)
                    }
                ),
                format: .number.precision(.fractionLength(0...2))
            )
            .frame(width: 52)
            .font(.caption.monospacedDigit())
            .accessibilityLabel(title)
            Stepper("", value: $value, in: limits, step: step)
                .labelsHidden()
                .accessibilityLabel("\(title)を調整")
            Text("秒")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .help("\(title)（\(limits.lowerBound)〜\(limits.upperBound)秒）")
    }
}

/// One section's or group's animation settings in their own dialog, opened from the section row
/// or the group toolbar (user, 2026-12-19): the transition and its fade length, and for a section
/// the image's entry and exit animation lengths. Each value is typed or stepped on its own.
struct ClipAnimationSheet: View {
    let model: ExportModel
    let target: ClipAnimationTarget
    @Environment(\.dismiss) private var dismiss
    @State private var linkedVerticalCrop = true
    @State private var linkedCropZoom = 1.0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(heading).font(.headline)
            transitionControls
            cropZoomControls
            if case .range = target {
                imageAnimationControls
                bgmFadeControls
            }
            HStack {
                Spacer()
                Button("閉じる") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { loadLinkedGroup() }
    }

    private func loadLinkedGroup() {
        guard case .link(let link) = target,
            let saved = model.linkedGroupSettings(for: link)
        else { return }
        linkedVerticalCrop = saved.verticalCropEnabled
        linkedCropZoom = saved.cropZoom
    }

    private var heading: String {
        switch target {
        case .range(let range): "切り抜き区間詳細設定（範囲\(number(of: range))）"
        case .link: "リンクしたグループの詳細設定"
        case .group: "切り抜きグループ詳細設定"
        }
    }

    /// Per-section crop zoom override, or the group's own crop settings for the group target
    /// (user, 2026-12-23). Zoom 1.0 keeps the whole frame.
    @ViewBuilder
    private var cropZoomControls: some View {
        switch target {
        case .range(let range):
            if let live = liveRange ?? Optional(range) {
                Divider()
                Text("クロップ拡大率").font(.subheadline)
                VStack(alignment: .leading, spacing: 2) {
                    Text("拡大率").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        TextField(
                            "倍",
                            value: Binding(
                                get: { live.cropZoom ?? group?.cropZoom ?? 1.0 },
                                set: { model.setCropZoom($0, for: live) }),
                            format: .number.precision(.fractionLength(0...2))
                        )
                        .frame(width: 52)
                        .font(.caption.monospacedDigit())
                        .accessibilityLabel("この区間のクロップ拡大率")
                        Text("倍").font(.caption).foregroundStyle(.secondary)
                        if live.cropZoom != nil {
                            Button("グループに従う") {
                                model.setCropZoom(nil, for: live)
                            }
                            .font(.caption)
                            .accessibilityLabel("この区間のクロップ拡大率をグループの既定に戻す")
                        }
                    }
                }
                Text(
                    "グループの拡大率: "
                        + String(format: "%.2f", group?.cropZoom ?? 1.0)
                        + "倍（1.0で全体のまま）"
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        case .group:
            if let group {
                Divider()
                Text("クロップ").font(.subheadline)
                Toggle(
                    "顔に合わせてクロップ",
                    isOn: Binding(
                        get: { group.cropEnabled },
                        set: { model.setGroupCrop(enabled: $0) })
                )
                .toggleStyle(.checkbox)
                Toggle(
                    "縦画面クロップ",
                    isOn: Binding(
                        get: { group.verticalCropEnabled },
                        set: { model.setGroupVerticalCrop(enabled: $0) })
                )
                .toggleStyle(.checkbox)
                .accessibilityLabel("グループの縦画面クロップ")
                VStack(alignment: .leading, spacing: 2) {
                    Text("拡大率").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        TextField(
                            "倍",
                            value: Binding(
                                get: { group.cropZoom },
                                set: { model.setGroupCropZoom($0) }),
                            format: .number.precision(.fractionLength(0...2))
                        )
                        .frame(width: 52)
                        .font(.caption.monospacedDigit())
                        .accessibilityLabel("グループのクロップ拡大率")
                        Text("倍").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .disabled(!group.verticalCropEnabled && !group.cropEnabled)
                .opacity(group.verticalCropEnabled ? 1 : 0.45)
                if !group.verticalCropEnabled {
                    Text("このグループでは縦画面クロップが無効です")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                Text("1.0で全体のまま。区間ごとに上書きできます")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        case .link:
            if let link = liveLink {
                Divider()
                Text("クロップ").font(.subheadline)
                Toggle(
                    "縦画面クロップ",
                    isOn: Binding(
                        get: { linkedVerticalCrop },
                        set: { on in
                            linkedVerticalCrop = on
                            model.setLinkedGroupVerticalCrop(on, for: link)
                        })
                )
                .toggleStyle(.checkbox)
                .accessibilityLabel("リンク先グループの縦画面クロップ")
                VStack(alignment: .leading, spacing: 2) {
                    Text("拡大率").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        TextField(
                            "倍",
                            value: Binding(
                                get: { linkedCropZoom },
                                set: { value in
                                    let clamped = CropWindow.clampedZoom(value)
                                    linkedCropZoom = clamped
                                    model.setLinkedGroupCropZoom(clamped, for: link)
                                }),
                            format: .number.precision(.fractionLength(0...2))
                        )
                        .frame(width: 52)
                        .font(.caption.monospacedDigit())
                        .accessibilityLabel("リンク先グループのクロップ拡大率")
                        Text("倍").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .disabled(!linkedVerticalCrop)
                .opacity(linkedVerticalCrop ? 1 : 0.45)
                if !linkedVerticalCrop {
                    Text("このグループでは縦画面クロップが無効です")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                Text("リンク先グループ「\(link.group)」の設定として保存")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func number(of range: ExportRange) -> Int {
        (model.ranges.firstIndex { $0.id == range.id } ?? 0) + 1
    }

    private var group: ExportGroup? {
        model.groups.indices.contains(model.selectedGroupIndex)
            ? model.groups[model.selectedGroupIndex] : nil
    }

    private var liveRange: ExportRange? {
        guard case .range(let range) = target else { return nil }
        return model.ranges.first { $0.id == range.id } ?? range
    }

    private var liveLink: LinkedGroup? {
        guard case .link(let link) = target else { return nil }
        return model.items.compactMap(\.link).first { $0.id == link.id } ?? link
    }

    private var transition: GroupTransition {
        switch target {
        case .range: liveRange?.transition ?? group?.transition ?? .cut
        case .link: liveLink?.transition ?? group?.transition ?? .cut
        case .group: group?.transition ?? .cut
        }
    }

    private var transitionBinding: Binding<GroupTransition> {
        Binding(
            get: { transition },
            set: { choice in
                switch target {
                case .range(let range): model.setTransition(choice, for: range)
                case .link(let link): model.setTransition(choice, forLink: link.id)
                case .group: model.setTransition(choice)
                }
            })
    }

    /// The transition the section or link would follow when it sets none of its own.
    private var ownTransition: Binding<GroupTransition?> {
        Binding(
            get: {
                switch target {
                case .range: liveRange?.transition
                case .link: liveLink?.transition
                case .group: nil
                }
            },
            set: { choice in
                switch target {
                case .range(let range): model.setTransition(choice, for: range)
                case .link(let link): model.setTransition(choice, forLink: link.id)
                case .group: if let choice { model.setTransition(choice) }
                }
            })
    }

    private var fade: Binding<Double> {
        Binding(
            get: {
                switch target {
                case .range: liveRange?.fadeSeconds ?? group?.fadeSeconds ?? 0.5
                case .link: liveLink?.fadeSeconds ?? group?.fadeSeconds ?? 0.5
                case .group: group?.fadeSeconds ?? 0.5
                }
            },
            set: { seconds in
                switch target {
                case .range(let range): model.setFadeSeconds(seconds, for: range)
                case .link(let link): model.setFadeSeconds(seconds, forLink: link.id)
                case .group: model.setFadeSeconds(seconds)
                }
            })
    }

    @ViewBuilder
    private var transitionControls: some View {
        HStack(spacing: 8) {
            Text("切り替え").font(.caption).frame(width: 70, alignment: .leading)
            if case .group = target {
                Picker("切り替え", selection: transitionBinding) {
                    ForEach(GroupTransition.allCases) { choice in
                        Text(choice.label).tag(choice)
                    }
                }
                .labelsHidden()
                .accessibilityLabel("グループの切り替え")
            } else {
                Picker(
                    "切り替え",
                    selection: Binding(
                        get: { ownTransition.wrappedValue },
                        set: { ownTransition.wrappedValue = $0 })
                ) {
                    Text("グループに従う（\(group?.transition.label ?? GroupTransition.cut.label)）")
                        .tag(GroupTransition?.none)
                    ForEach(GroupTransition.allCases) { choice in
                        Text(choice.label).tag(GroupTransition?.some(choice))
                    }
                }
                .labelsHidden()
                .accessibilityLabel("この区間の切り替え")
            }
        }
        HStack(spacing: 8) {
            Text("フェード時間").font(.caption).frame(width: 70, alignment: .leading)
            AnimationSecondsField(
                title: "フェード時間（秒）", limits: 0.1...3, step: 0.1, value: fade
            )
            .disabled(!transition.fades)
        }
    }

    /// The section's own BGM fade-in and fade-out seconds; nil follows the group's default
    /// (user, 2026-12-19: moved off the row into this dialog).
    @ViewBuilder
    private var bgmFadeControls: some View {
        if let range = liveRange {
            Divider()
            Text("BGMフェード").font(.subheadline)
            VStack(alignment: .leading, spacing: 2) {
                Text("入り").font(.caption).foregroundStyle(.secondary)
                AnimationSecondsField(
                    title: "BGMの入りフェード（秒）", limits: 0...3, step: 0.05,
                    value: bgmFadeBinding(range, edge: .start))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("抜け").font(.caption).foregroundStyle(.secondary)
                AnimationSecondsField(
                    title: "BGMの抜けフェード（秒）", limits: 0...3, step: 0.05,
                    value: bgmFadeBinding(range, edge: .end))
            }
            if range.bgmFadeIn != nil || range.bgmFadeOut != nil {
                Button("グループの既定に戻す") {
                    model.setBGMFade(nil, edge: .start, for: range)
                    model.setBGMFade(nil, edge: .end, for: range)
                }
                .help("この区間のBGMフェードをグループの既定値に戻します")
                .accessibilityLabel("BGMフェードをグループの既定に戻す")
            }
            Text("グループの既定: \(String(format: "%.2f", model.bgmDefaultFade))秒")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func bgmFadeBinding(_ range: ExportRange, edge: BGMFadeEdge) -> Binding<Double> {
        Binding(
            get: {
                (edge == .start ? range.bgmFadeIn : range.bgmFadeOut) ?? model.bgmDefaultFade
            },
            set: { model.setBGMFade($0, edge: edge, for: range) })
    }

    @ViewBuilder
    private var imageAnimationControls: some View {
        if let range = liveRange {
            Divider()
            Text("画像アニメーション").font(.subheadline)
            animationRow("入り", range: range, entry: true)
            animationRow("出", range: range, entry: false)
        }
    }

    @ViewBuilder
    private func animationRow(_ title: String, range: ExportRange, entry: Bool) -> some View {
        let animation =
            entry ? (range.imageEntryAnimation ?? .none) : (range.imageExitAnimation ?? .none)
        HStack(spacing: 8) {
            Text(title).font(.caption).frame(width: 70, alignment: .leading)
            Picker(title, selection: animationBinding(entry: entry)) {
                ForEach(ClipImageAnimation.allCases) { choice in
                    Text(choice.label).tag(choice)
                }
            }
            .labelsHidden()
            .frame(width: 120)
            .accessibilityLabel("\(title)のアニメーション")
            if animation != .none {
                AnimationSecondsField(
                    title: "\(title)アニメーション時間（秒）", limits: 0.05...2, step: 0.05,
                    value: secondsBinding(entry: entry))
            }
        }
    }

    private func animationBinding(entry: Bool) -> Binding<ClipImageAnimation> {
        Binding(
            get: {
                guard let range = liveRange else { return .none }
                return entry
                    ? (range.imageEntryAnimation ?? .none) : (range.imageExitAnimation ?? .none)
            },
            set: { choice in
                guard var range = liveRange else { return }
                let stored: ClipImageAnimation? = choice == .none ? nil : choice
                if entry {
                    range.imageEntryAnimation = stored
                } else {
                    range.imageExitAnimation = stored
                }
                model.update(range)
            })
    }

    private func secondsBinding(entry: Bool) -> Binding<Double> {
        Binding(
            get: {
                guard let range = liveRange else { return ClipImageAnimation.animationSeconds }
                return entry ? range.entrySeconds : range.exitSeconds
            },
            set: { seconds in
                guard var range = liveRange else { return }
                let stored: Double? =
                    abs(seconds - ClipImageAnimation.animationSeconds) < 0.0005
                    ? nil : seconds
                if entry {
                    range.imageEntrySeconds = stored
                } else {
                    range.imageExitSeconds = stored
                }
                model.update(range)
            })
    }
}
