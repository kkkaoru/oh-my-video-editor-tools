import MusicGenerateCore
import SwiftUI

/// Every lane at once, as a row of channel strips: the level and pan of each track beside the others,
/// so a balance is set by looking at one screen instead of clicking through the lanes.
struct MixerView: View {
    @Bindable var model: AppModel
    let project: Project

    var body: some View {
        let lanes = project.arrangement.lanes
        return VStack(spacing: 0) {
            if lanes.isEmpty {
                Text("No lanes yet — a song's audio and every sample land on their own lane.")
                    .font(.caption)
                    .foregroundStyle(A11y.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(lanes) { lane in
                            strip(lane)
                        }
                        masterStrip
                    }
                    .padding(10)
                }
                Divider()
                HStack(spacing: 6) {
                    Text(lanes.count == 1 ? "1 lane" : "\(lanes.count) lanes")
                    Text("·")
                    Text(Loc.t("The mix is what export writes"))
                    Spacer()
                }
                .font(.system(size: 10))
                .foregroundStyle(A11y.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
            }
        }
    }

    private func strip(_ lane: Lane) -> some View {
        VStack(spacing: 6) {
            Capsule()
                .fill(Color(hue: lane.hue, saturation: 0.55, brightness: 0.85))
                .frame(height: 3)
            Text(lane.name)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(width: 84, height: 26)
            HStack(spacing: 4) {
                Button {
                    model.updateLane(lane.id) { $0.muted.toggle() }
                } label: {
                    Image(systemName: lane.muted ? "speaker.slash.fill" : "speaker.wave.2")
                        .font(.system(size: 9))
                        .foregroundStyle(lane.muted ? A11y.warning : A11y.secondary)
                }
                .buttonStyle(.borderless)
                .help("Mute this lane")
                Button {
                    model.updateLane(lane.id) { $0.solo.toggle() }
                } label: {
                    Text("S")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(lane.solo ? Color.accentColor : A11y.secondary)
                }
                .buttonStyle(.borderless)
                .help("Solo this lane")
            }
            Text("Level")
                .font(.system(size: 9))
                .foregroundStyle(A11y.secondary)
            Slider(
                value: Binding(
                    get: { lane.volume },
                    set: { value in model.updateLane(lane.id) { $0.volume = value } }
                ), in: 0...1.5
            )
            .controlSize(.mini)
            .frame(width: 84)
            .help("Lane level")
            Text(level(lane.volume))
                .font(.system(size: 9).monospacedDigit())
                .foregroundStyle(A11y.secondary)
            Slider(
                value: Binding(
                    get: { lane.pan },
                    set: { value in model.updateLane(lane.id) { $0.pan = value } }
                ), in: -1...1
            )
            .controlSize(.mini)
            .frame(width: 84)
            .help("Pan")
            Text(pan(lane.pan))
                .font(.system(size: 9).monospacedDigit())
                .foregroundStyle(A11y.secondary)
            Text(effects(lane.effects))
                .font(.system(size: 9))
                .foregroundStyle(A11y.secondary)
                .multilineTextAlignment(.center)
                .frame(width: 84, height: 24)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(Color.primary.opacity(lane.muted ? 0.02 : 0.05))
        )
        .opacity(lane.muted ? 0.6 : 1)
    }

    /// The whole mix's fader, after every lane: one level and the limiter that keeps it whole.
    private var masterStrip: some View {
        VStack(spacing: 6) {
            Capsule()
                .fill(A11y.accent)
                .frame(height: 3)
            Text(Loc.t("Master"))
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 84, height: 26)
            HStack(spacing: 4) {
                Button {
                    model.mutateArrangement { $0.limiter.toggle() }
                } label: {
                    Image(
                        systemName: project.arrangement.limiter
                            ? "waveform.path.ecg" : "waveform"
                    )
                    .font(.system(size: 9))
                    .foregroundStyle(
                        project.arrangement.limiter ? A11y.accent : A11y.secondary)
                }
                .buttonStyle(.borderless)
                .help(Loc.t("Limiter"))
                .accessibilityLabel(Loc.t("Limiter"))
                Text(Loc.t(project.arrangement.limiter ? "Limiter on" : "Limiter off"))
                    .font(.system(size: 9))
                    .foregroundStyle(A11y.secondary)
            }
            Text(Loc.t("Level"))
                .font(.system(size: 9))
                .foregroundStyle(A11y.secondary)
            Slider(
                value: Binding(
                    get: { project.arrangement.masterGain },
                    set: { value in model.mutateArrangement { $0.masterGain = value } }
                ), in: 0...1.5
            )
            .controlSize(.mini)
            .frame(width: 84)
            .help(Loc.t("Master level"))
            .accessibilityLabel(Loc.t("Master level"))
            Text(level(project.arrangement.masterGain))
                .font(.system(size: 9).monospacedDigit())
                .foregroundStyle(A11y.secondary)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(A11y.accent.opacity(0.08))
        )
    }

    /// The level as a mixer reads it: a fraction of the fader's top, in decibels.
    private func level(_ volume: Double) -> String {
        guard volume > 0 else { return "−∞ dB" }
        let db = 20 * log10(volume)
        return String(format: "%+.1f dB", db)
    }

    private func pan(_ pan: Double) -> String {
        let value = Int((pan * 100).rounded())
        if value == 0 { return "C" }
        return value < 0 ? "L\(-value)" : "R\(value)"
    }

    /// The effects that are actually on, so a strip says what it is doing.
    private func effects(_ effects: ChannelEffects) -> String {
        var parts: [String] = []
        if effects.reverb > 0 { parts.append("Rev \(Int(effects.reverb * 100))%") }
        if effects.delay > 0 { parts.append("Dly \(Int(effects.delay * 100))%") }
        if effects.lowCutHz > 0 { parts.append("Cut \(Int(effects.lowCutHz))Hz") }
        if effects.drive > 1 { parts.append("Drive \(String(format: "%.1f", effects.drive))") }
        if effects.chorus > 0 { parts.append("Chorus") }
        if effects.bitcrush > 0 { parts.append("Crush") }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }
}
