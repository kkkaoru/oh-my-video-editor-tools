import Foundation
import SwiftUI
import Testing
import ViewInspector

@testable import TranscriptViewer

@MainActor
struct EffectLibraryTests {
    struct Fixture {
        let root: URL
        let library: URL

        init() throws {
            root = try transcriptTestWorkRoot().appending(
                path: "effect-library-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            library = root.appending(path: "effects-library.json")
        }

        func remove() throws { try FileManager.default.removeItem(at: root) }
    }

    @Test func editingARegisteredPresetPersistsWithoutRenamingOrChangingOtherPresets() throws {
        let fixture = try Fixture()
        defer { #expect(throws: Never.self) { try fixture.remove() } }
        var original = ClipEffect()
        original.text = "販売期間\n12/18 19:00 〜 2/8 00:00"
        original.soundID = "kaminnuki-2"
        let preset = EffectLibraryPreset(name: "販売期間", effect: original)
        let other = EffectLibraryPreset(name: "GetIt!", effect: ClipEffect())
        try EffectLibraryStore.save(
            EffectLibrary(presets: [preset, other]), to: fixture.library)

        let model = ExportModel(
            exporter: { _, _ in }, space: ExportModelTests.roomy,
            effectLibraryURL: fixture.library)
        #expect(model.effectLibrary.presets.count == 2)

        var edited = original
        edited.text = "編集後のテキスト\n12/25 00:00"
        edited.fontSize = 96
        edited.animation = .fade
        edited.soundID = "getit-getit"
        model.updateLibraryPreset(preset, effect: edited)

        #expect(model.status == nil)
        #expect(model.effectLibrary.presets[0].id == preset.id)
        #expect(model.effectLibrary.presets[0].name == "販売期間")
        #expect(model.effectLibrary.presets[0].effect == edited)
        #expect(model.effectLibrary.presets[1] == other)

        let reopened = ExportModel(
            exporter: { _, _ in }, space: ExportModelTests.roomy,
            effectLibraryURL: fixture.library)
        #expect(reopened.effectLibrary.presets[0].id == preset.id)
        #expect(reopened.effectLibrary.presets[0].name == "販売期間")
        #expect(reopened.effectLibrary.presets[0].effect == edited)
        #expect(reopened.effectLibrary.presets[1] == other)
    }

    @Test func editingALibraryPresetKeepsItsEffectIDEvenWhenGivenAFreshDraftID() throws {
        let fixture = try Fixture()
        defer { #expect(throws: Never.self) { try fixture.remove() } }
        let preset = EffectLibraryPreset(name: "販売期間", effect: ClipEffect())
        try EffectLibraryStore.save(EffectLibrary(presets: [preset]), to: fixture.library)
        let model = ExportModel(
            exporter: { _, _ in }, space: ExportModelTests.roomy,
            effectLibraryURL: fixture.library)

        var draft = ClipEffect()
        draft.text = "修正後"
        #expect(draft.id != preset.effect.id)
        model.updateLibraryPreset(preset, effect: draft)

        #expect(model.effectLibrary.presets[0].effect.id == preset.effect.id)
        #expect(model.effectLibrary.presets[0].effect.text == "修正後")
        let reopened = ExportModel(
            exporter: { _, _ in }, space: ExportModelTests.roomy,
            effectLibraryURL: fixture.library)
        #expect(reopened.effectLibrary.presets[0].effect.id == preset.effect.id)
        #expect(reopened.effectLibrary.presets[0].effect.text == "修正後")
    }

    @Test func currentAcceptedSettingsAreTheEffectLibraryDefaults() throws {
        let fixture = try Fixture()
        defer { #expect(throws: Never.self) { try fixture.remove() } }
        let model = ExportModel(
            exporter: { _, _ in }, space: ExportModelTests.roomy,
            effectLibraryURL: fixture.library)
        model.createNewEffectPreset()
        let preset = try #require(model.effectLibrary.presets.first)
        let effect = preset.effect
        #expect(effect.fontFamily == "NotoSansJP-Thin_Bold")
        #expect(effect.fontSize == 82.9558)
        #expect(effect.shadowOpacity == 0.25)
        #expect(effect.shadowDistance == 12)
        #expect(effect.shadowBlur == 28)
        #expect(effect.soundGroup == "かみぬき")
        #expect(effect.soundID == "kaminnuki-2")
        #expect(effect.extraSeconds == 0.5)
        #expect(effect.text == "販売期間\n12/18 19:00 〜 2/8 00:00")
    }

    @Test func theEffectsLibraryWindowOffersAnEditControlForEachPreset() throws {
        let fixture = try Fixture()
        defer { #expect(throws: Never.self) { try fixture.remove() } }
        let preset = EffectLibraryPreset(name: "販売期間", effect: ClipEffect())
        try EffectLibraryStore.save(EffectLibrary(presets: [preset]), to: fixture.library)
        let model = ExportModel(
            exporter: { _, _ in }, space: ExportModelTests.roomy,
            effectLibraryURL: fixture.library)
        let view = EffectLibraryView(model: model)
        #expect(
            throws: Never.self,
            "the effects library window should offer editing for a registered preset"
        ) {
            try view.inspect().find(viewWithAccessibilityLabel: "販売期間を編集")
        }
    }
}
