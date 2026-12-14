import AVFoundation
import MusicGenerateCore
import SwiftUI

/// Hears the takes of one song against each other, the way a studio A/Bs two mixes.
///
/// Every take starts together on the same clock and only the chosen one is audible, so switching
/// keeps the place and the play state; a click on a take switches, and the star marks the one to keep.
struct TakeCompareView: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var player = TakeComparePlayer()
    @State private var chosen: UUID?

    private var takes: [Take] {
        TakeCompare.selection(from: model.project?.takes ?? [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(Loc.t("Compare takes"))
                .font(.headline)
            Text(Loc.t("They play together from the same second; only the chosen one is heard."))
                .font(.caption)
                .foregroundStyle(A11y.secondary)

            ForEach(takes) { take in
                row(take)
            }

            HStack(spacing: 10) {
                Button {
                    player.toggle()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                }
                .disabled(takes.isEmpty)
                Slider(
                    value: Binding(
                        get: { player.duration > 0 ? player.position / player.duration : 0 },
                        set: { player.seek(toFraction: $0) }
                    ), in: 0...1)
                Text(player.timeText)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(A11y.secondary)
            }

            HStack {
                Button(Loc.t("Keep the starred take")) {
                    model.keepStarredTake()
                    dismiss()
                }
                .disabled(!takes.contains(where: \.starred))
                Spacer()
                Button(Loc.t("Done")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 460)
        .onAppear {
            chosen =
                model.project?.audioFile.flatMap { file in
                    takes.first { $0.file == file }?.id
                } ?? takes.first?.id
            load()
        }
        .onDisappear { player.stop() }
    }

    private func row(_ take: Take) -> some View {
        let isChosen = take.id == chosen
        return HStack(spacing: 8) {
            Button {
                chosen = take.id
                player.choose(take.id)
            } label: {
                Image(systemName: isChosen ? "largecircle.fill.circle" : "circle")
            }
            .buttonStyle(.borderless)
            VStack(alignment: .leading, spacing: 1) {
                Text(take.createdAt.formatted(date: .omitted, time: .shortened))
                Text(String(format: "%.1f s", take.seconds))
                    .font(.caption2)
                    .foregroundStyle(A11y.secondary)
            }
            Spacer()
            Button {
                model.starTake(take.id)
            } label: {
                Image(systemName: take.starred ? "star.fill" : "star")
                    .foregroundStyle(take.starred ? A11y.star : A11y.secondary)
            }
            .buttonStyle(.borderless)
            .help("Star the take worth keeping")
        }
        .padding(6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isChosen ? Color.accentColor.opacity(0.15) : Color.primary.opacity(0.03))
        )
    }

    private func load() {
        guard let project = model.project else { return }
        let bundle = model.store.bundleURL(for: project.id)
        let files = takes.reduce(into: [UUID: URL]()) { result, take in
            result[take.id] = bundle.appending(path: take.file)
        }
        player.load(files, chosen: chosen)
    }
}
