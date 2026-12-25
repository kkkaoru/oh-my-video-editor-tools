import CaptionRender
import Foundation
import Testing

@testable import TranscriptViewer

@MainActor
struct AudioCorrectionModelTests {
    @Test func defaultsToOffForBothPlaybackAndExport() throws {
        let suite = "AudioCorrectionModelTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // Old builds stored enable switches; the new default must still be off.
        defaults.set(true, forKey: "TranscriptViewer.audioCorrectionPlayback")
        defaults.set(true, forKey: "TranscriptViewer.audioCorrectionExport")
        defaults.set(true, forKey: "TranscriptViewer.audioCorrectionEnabled")

        let model = AudioCorrectionModel(defaults: defaults)
        #expect(model.playbackLevel == .off)
        #expect(model.exportLevel == .off)
        #expect(!model.playbackConfiguration.isEnabled)
        #expect(!model.exportConfiguration.isEnabled)
        #expect(AudioCorrectionLevel.allCases.map(\.label) == ["無し", "弱め", "標準", "強め"])
    }

    @Test func playbackAndExportStrengthPersistIndependently() throws {
        let suite = "AudioCorrectionModelTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = AudioCorrectionModel(defaults: defaults)
        var changes = 0
        model.onChange = { changes += 1 }
        model.playbackLevel = .light
        #expect(model.playbackConfiguration.isEnabled)
        #expect(model.playbackConfiguration.maxMidReductionDB == 12)
        #expect(model.playbackConfiguration.maxAirRestoreDB == 6)
        #expect(!model.exportConfiguration.isEnabled)
        model.exportLevel = .strong
        #expect(model.exportConfiguration.isEnabled)
        #expect(model.exportConfiguration.maxMidReductionDB == 24)
        #expect(model.exportConfiguration.maxAirRestoreDB == 14)
        #expect(changes == 2)
        model.playbackLevel = .light
        #expect(changes == 2)

        let restored = AudioCorrectionModel(defaults: defaults)
        #expect(restored.playbackLevel == .light)
        #expect(restored.exportLevel == .strong)
    }

    @Test func offDisablesCorrectionAndStandardMatchesTheReport() {
        let model = AudioCorrectionModel(defaults: nil)
        #expect(model.playbackLevel == .off)
        model.playbackLevel = .standard
        #expect(model.playbackConfiguration.isEnabled)
        #expect(model.playbackConfiguration.maxMidReductionDB == 20)
        #expect(model.playbackConfiguration.maxAirRestoreDB == 10)
        model.playbackLevel = .off
        #expect(!model.playbackConfiguration.isEnabled)
    }
}
