import AppKit
import MusicGenerateCore
import SwiftUI

/// Every part of the score, one row each: hear it alone, write it as its own MIDI file, or drop it.
///
/// The whole-song transport keeps its place, so auditioning a part never moves what is being edited;
/// a part heard here is played by its own player at the score's tempo.
struct MidiPanelView: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var preview = ScorePlayer()
    @State private var playing: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(Loc.t("MIDI per part")).font(.title3).bold()
            Text(Loc.t("Each part of the score can be heard and written on its own."))
                .font(.caption)
                .foregroundStyle(A11y.secondary)
            if let project = model.project, !project.score.tracks.isEmpty {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(project.score.tracks) { track in
                            row(track, score: project.score)
                        }
                    }
                }
            } else {
                Text(Loc.t("This song has no notes yet."))
                    .foregroundStyle(A11y.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            }
            HStack {
                Spacer()
                Button(Loc.t("Done")) {
                    preview.pause()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 460, height: 420)
        .onDisappear { preview.pause() }
    }

    private func row(_ track: Track, score: Score) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(track.name).font(.callout)
                Text("\(track.notes.count) \(Loc.t("notes"))")
                    .font(.caption)
                    .foregroundStyle(A11y.secondary)
            }
            Spacer()
            Button {
                play(track, score: score)
            } label: {
                Label(
                    Loc.t(playing == track.id ? "Stop" : "Play this part"),
                    systemImage: playing == track.id ? "stop.fill" : "play.fill")
            }
            .labelStyle(.iconOnly)
            .disabled(track.notes.isEmpty)
            .help(Loc.t("Play this part"))
            Button {
                write(track)
            } label: {
                Label(Loc.t("Write this part as MIDI"), systemImage: "square.and.arrow.up")
            }
            .labelStyle(.iconOnly)
            .disabled(track.notes.isEmpty)
            .help(Loc.t("Write this part as MIDI"))
            Button {
                if playing == track.id {
                    preview.pause()
                    playing = nil
                }
                model.removeTrack(track.id)
            } label: {
                Label(Loc.t("Delete this part"), systemImage: "trash")
            }
            .labelStyle(.iconOnly)
            .help(Loc.t("Delete this part"))
        }
        .padding(8)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }

    private func play(_ track: Track, score: Score) {
        if playing == track.id {
            preview.pause()
            playing = nil
            return
        }
        model.pausePlayback(except: .part)
        preview.score = score.restricted(to: [track.id])
        preview.rewind()
        preview.play()
        playing = track.id
    }

    private func write(_ track: Track) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(track.name).mid"
        panel.allowedContentTypes = [.midi]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.exportTrack(track.id, to: url)
    }
}
