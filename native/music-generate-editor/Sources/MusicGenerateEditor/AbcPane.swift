import MusicGenerateCore
import SwiftUI

/// The score as ABC text, for editing by hand: what ACE Music sings from, so it can be read and
/// corrected where the notation is what matters. The text is written from the score; reading it
/// back replaces the notes, and a line that does not parse says why instead of emptying the score.
struct AbcPane: View {
    let score: Score
    let title: String
    /// Called with the parsed score when the text is read back.
    var apply: (Score) -> Void

    @State private var text = ""
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button(Loc.t("Write it from the notes")) {
                    text = AbcWriter.encode(score, title: title)
                }
                .help(Loc.t("Put the score back as text, dropping hand edits"))
                Button(Loc.t("Read it into the notes")) { read() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .help(Loc.t("Replace the notes with this text"))
                Spacer()
                if let message {
                    Text(message).font(.caption).foregroundStyle(A11y.secondary).lineLimit(2)
                }
            }
            .padding(8)
            Divider()
            TextEditor(text: $text)
                .font(.system(size: 12, design: .monospaced))
                .textEditorStyle(.plain)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .onAppear {
            if text.isEmpty { text = AbcWriter.encode(score, title: title) }
        }
    }

    private func read() {
        do {
            let parsed = try AbcScore.decode(text, ppq: score.ppq)
            apply(parsed)
            message = Loc.t("Read") + " \(parsed.noteCount) " + Loc.t("notes")
        } catch {
            message = "\(error)"
        }
    }
}
