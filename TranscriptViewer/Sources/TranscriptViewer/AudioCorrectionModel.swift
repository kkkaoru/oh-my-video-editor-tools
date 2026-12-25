import CaptionRender
import Foundation
import Observation

/// How strongly the report-driven voice correction cuts the harsh 2-5 kHz band and restores air.
enum AudioCorrectionLevel: String, CaseIterable, Identifiable, Sendable {
    case off
    case light
    case standard
    case strong

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: "無し"
        case .light: "弱め"
        case .standard: "標準"
        case .strong: "強め"
        }
    }

    var isEnabled: Bool { self != .off }

    var maxMidReductionDB: Double {
        switch self {
        case .off: 0
        case .light: 12
        case .standard: 20
        case .strong: 24
        }
    }

    var maxAirRestoreDB: Double {
        switch self {
        case .off: 0
        case .light: 6
        case .standard: 10
        case .strong: 14
        }
    }
}

/// The Viewer's audio correction choices: one strength for transcript playback and one for
/// export, both persisted and defaulting to off. There are no separate enable checkboxes.
@MainActor @Observable
final class AudioCorrectionModel {
    static let playbackLevelKey = "TranscriptViewer.audioCorrectionPlaybackLevel"
    static let exportLevelKey = "TranscriptViewer.audioCorrectionExportLevel"

    var playbackLevel: AudioCorrectionLevel {
        didSet {
            guard playbackLevel != oldValue else { return }
            defaults?.set(playbackLevel.rawValue, forKey: Self.playbackLevelKey)
            onChange?()
        }
    }

    var exportLevel: AudioCorrectionLevel {
        didSet {
            guard exportLevel != oldValue else { return }
            defaults?.set(exportLevel.rawValue, forKey: Self.exportLevelKey)
            onChange?()
        }
    }

    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private let defaults: UserDefaults?

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        self.playbackLevel =
            defaults?.string(forKey: Self.playbackLevelKey)
            .flatMap(AudioCorrectionLevel.init(rawValue:)) ?? .off
        self.exportLevel =
            defaults?.string(forKey: Self.exportLevelKey)
            .flatMap(AudioCorrectionLevel.init(rawValue:)) ?? .off
    }

    private func configuration(for level: AudioCorrectionLevel) -> AudioCorrectionConfiguration {
        AudioCorrectionConfiguration(
            isEnabled: level.isEnabled,
            maxMidReductionDB: level.maxMidReductionDB,
            maxAirRestoreDB: level.maxAirRestoreDB)
    }

    var playbackConfiguration: AudioCorrectionConfiguration {
        configuration(for: playbackLevel)
    }

    var exportConfiguration: AudioCorrectionConfiguration {
        configuration(for: exportLevel)
    }
}
