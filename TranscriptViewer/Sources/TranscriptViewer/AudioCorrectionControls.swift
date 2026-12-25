import SwiftUI

/// The single human-facing strength selector for audio correction: off, light, standard, strong.
struct AudioCorrectionStrengthPicker: View {
    @Binding var level: AudioCorrectionLevel
    let help: String
    let accessibilityLabel: String

    var body: some View {
        Picker("補正の強さ", selection: $level) {
            ForEach(AudioCorrectionLevel.allCases) { choice in
                Text(choice.label).tag(choice)
            }
        }
        .pickerStyle(.menu)
        .fixedSize()
        .help(help)
        .accessibilityLabel(accessibilityLabel)
    }
}
