import SwiftUI

/// The Effects Library sub-window: list saved presets and manage them without touching the
/// selected group's inserted copies.
struct EffectLibraryView: View {
    static let windowID = "effects"

    @Bindable var model: ExportModel
    @Environment(\.dismiss) private var dismiss
    @State private var sheet: LibrarySheet?
    @State private var renameText = ""

    private enum LibrarySheet: Identifiable {
        case rename(EffectLibraryPreset)
        case edit(EffectLibraryPreset)

        var id: String {
            switch self {
            case .rename(let preset): "rename-\(preset.id)"
            case .edit(let preset): "edit-\(preset.id)"
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("エフェクトライブラリ").font(.headline)
                Spacer()
                Text("\(model.effectLibrary.presets.count)件")
                    .foregroundStyle(.secondary)
                Button("閉じる") { dismiss() }
            }
            HStack {
                Button("選択グループのエフェクトを登録") { model.registerGroupEffectsInLibrary() }
                Button("新しいエフェクトを作成") { model.createNewEffectPreset() }
                Spacer()
            }
            if model.effectLibrary.presets.isEmpty {
                Text("登録されたエフェクトはありません")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(model.effectLibrary.presets) { preset in
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(preset.name).font(.headline).lineLimit(2)
                                Text(preset.effect.text.replacingOccurrences(of: "\n", with: " / "))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                Text(
                                    "SE: \(preset.effect.soundGroup ?? "グループ無し") / "
                                        + "\(preset.effect.soundID ?? "無し")"
                                )
                                .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer()
                            Button("挿入") { model.insertEffectFromLibrary(preset) }
                            Button("編集") { sheet = .edit(preset) }
                                .accessibilityLabel("\(preset.name)を編集")
                            Button("名前変更") {
                                sheet = .rename(preset)
                                renameText = preset.name
                            }
                            Button("削除", role: .destructive) {
                                model.removeLibraryPreset(preset)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .padding(16)
        .frame(minWidth: 640, minHeight: 420)
        .onAppear { model.reloadEffectLibrary() }
        .sheet(item: $sheet) { open in
            switch open {
            case .rename(let preset):
                VStack(alignment: .leading, spacing: 12) {
                    Text("エフェクト名を変更").font(.headline)
                    TextField("名前", text: $renameText)
                        .textFieldStyle(.roundedBorder)
                    HStack {
                        Spacer()
                        Button("キャンセル") { sheet = nil }
                        Button("変更") {
                            model.renameLibraryPreset(preset, to: renameText)
                            sheet = nil
                        }
                        .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(20)
                .frame(width: 360)
            case .edit(let preset):
                ClipEffectSheet(
                    model: model, captions: model.captionsModel, effect: preset.effect,
                    onSave: { model.updateLibraryPreset(preset, effect: $0) },
                    applyCaptionDefaults: false)
            }
        }
    }
}
