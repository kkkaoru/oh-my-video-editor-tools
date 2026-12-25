import Foundation
import SwiftUI
import Testing
import TranscriptCore
import ViewInspector

@testable import TranscriptViewer

@MainActor
struct MarshmallowSheetTests {
    private static func toggle(
        _ view: InspectableView<ViewType.VStack>, _ title: String
    ) throws -> InspectableView<ViewType.Toggle> {
        let found = view.findAll(ViewType.Toggle.self).first {
            (try? $0.labelView().find(ViewType.Text.self).string()) == title
        }
        return try #require(found, "no toggle named \(title)")
    }

    @Test func sheetHasDisplayControlsAndDefaults() throws {
        let model = ExportModel()
        model.ranges = [ExportRange(start: 10, end: 30, showsMarshmallow: true)]
        let captions = CaptionsModel()
        let range = model.ranges[0]
        #expect(range.marshmallowWindow.start == 10)
        #expect(range.marshmallowWindow.end == 30)
        let sheet = MarshmallowSheet(model: model, captions: captions, range: range)
        let inspected = try sheet.inspect().vStack()
        try Self.toggle(inspected, "表示").tap()
        #expect(!model.ranges[0].showsMarshmallow)
        #expect(!captions.marshmallowEnabled)

        let enabled = ExportModel()
        enabled.ranges = [ExportRange(start: 10, end: 30)]
        let onCaptions = CaptionsModel()
        let enabledSheet = MarshmallowSheet(
            model: enabled, captions: onCaptions, range: enabled.ranges[0])
        let enabledView = try enabledSheet.inspect().vStack()
        try Self.toggle(enabledView, "表示").tap()
        #expect(enabled.ranges[0].showsMarshmallow)
        #expect(onCaptions.marshmallowEnabled)
    }

    @Test func zeroDurationRunsToSegmentEndAndMergesConsecutiveSegments() {
        let first = ExportRange(start: 10, end: 20, showsMarshmallow: true)
        let second = ExportRange(start: 20, end: 30, showsMarshmallow: true)
        #expect(first.marshmallowDurationSeconds == nil)
        #expect(first.marshmallowWindow.start == 10)
        #expect(first.marshmallowWindow.end == 20)
        let intervals = ExportModel.marshmallowIntervals(in: [first, second], rate: 30)
        #expect(
            intervals == [
                CaptionStandIn.MarshmallowSidecar.Interval(
                    startFrame: 300, endFrame: 900, hidesCaptions: false)
            ])
    }

    @Test func sheetHasMarshmallowPositionControlsAndNoSubtitleToggle() throws {
        let model = ExportModel()
        model.ranges = [ExportRange(start: 10, end: 30, showsMarshmallow: true)]
        let captions = CaptionsModel()
        let sheet = MarshmallowSheet(model: model, captions: captions, range: model.ranges[0])
        let view = try sheet.inspect().vStack()
        #expect(
            view.findAll(ViewType.Toggle.self).allSatisfy {
                (try? $0.labelView().find(ViewType.Text.self).string()) != "字幕表示"
            })
        #expect(throws: Never.self) {
            try view.find(viewWithAccessibilityLabel: "マシュマロの位置").picker()
        }
        #expect(throws: Never.self) {
            try view.find(viewWithAccessibilityLabel: "マシュマロの横のずらし（ピクセル、右が正）")
        }
        #expect(throws: Never.self) {
            try view.find(viewWithAccessibilityLabel: "マシュマロの縦のずらし（ピクセル、下が正）")
        }
        #expect(throws: Never.self) { try view.find(text: "位置をリセット") }
        captions.marshmallowPositionMode = .bottom
        captions.nudgeMarshmallow(x: 10, y: -5)
        #expect(captions.marshmallowOffsetX == 10)
        #expect(captions.marshmallowOffsetY == -5)
        captions.resetMarshmallowPosition()
        #expect(captions.marshmallowPositionMode == .plan)
        #expect(captions.marshmallowOffsetX == 0)
        #expect(captions.marshmallowOffsetY == 0)
    }

    @Test func footerHasNoMarshmallowSectionAndRowShowsOneIcon() throws {
        let session = PlaybackSession()
        session.export.ranges = [ExportRange(start: 0, end: 1)]
        let footer = try ExportFooter(session: session).inspect()
        #expect(
            footer.findAll(ViewType.Toggle.self).allSatisfy {
                (try? $0.labelView().find(ViewType.Text.self).string()) != "マシュマロ画像"
            })
        #expect(throws: Never.self) {
            try footer.find(viewWithAccessibilityLabel: "高画質化").picker()
        }
        let panel = try ExportPanel(session: session).inspect()
        #expect(throws: Never.self) {
            try panel.find(viewWithAccessibilityLabel: "範囲1のマシュマロ設定")
        }
        #expect(
            panel.findAll(ViewType.Toggle.self).allSatisfy {
                (try? $0.labelView().find(ViewType.Text.self).string()) != "マシュマロ"
            })
    }
}
