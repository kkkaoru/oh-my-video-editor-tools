import MusicGenerateCore
import SwiftUI

/// The note editor explained to someone who does not read music: what a note is, how to read the
/// roll, how to draw one line, and what the checks complain about.
///
/// The key table is `EditorCommand` itself, so the sheet can never document a key the editor does
/// not run.
struct NotesHelpView: View {
    @Environment(\.dismiss) private var dismiss

    private static let sections: [(String, [String])] = [
        (
            "What a note is",
            [
                "A note has a pitch — how high it sounds — and a length, which is how long it rings.",
                "Pitch is written the way Logic Pro writes it, so middle C is C4 (MIDI 60).",
                "The engine takes the notes as they are and arranges everything else around them.",
            ]
        ),
        (
            "Reading the roll",
            [
                "Time runs left to right; one column of keys on the left is the pitch.",
                "A block's left edge is when the note starts, its width is how long it lasts.",
                "The ruler shows the bars and the chords; the bright line is where the music is.",
                "Drag anywhere on the ruler to seek — playing or stopped, the grid follows.",
            ]
        ),
        (
            "Drawing a melody",
            [
                "Draw (B) writes a note at the grid; select (V) picks and moves them; erase (E) removes.",
                "Click the piano keys under the grid, then type A W S E D F T G Y H U J K to play notes in.",
                "Shift-click adds to the selection; with several notes the bar under the grid moves them all.",
                "Snap keeps drawn notes on the beat; turn it off to write between beats.",
            ]
        ),
        (
            "Words under the notes",
            [
                "With lyrics in the song, each line is drawn under the notes that sing it, split into syllables.",
                "≈ marks the editor's guess at the split — it is not what the engine will sing.",
                "A line with more syllables than notes is tinted; add notes or shorten the line.",
            ]
        ),
        (
            "Chords and key",
            [
                "A chord written on a bar carries on until the next one.",
                "The key and scale are handed to the engine as the nearest major or minor key.",
            ]
        ),
        (
            "Parts",
            [
                "One part is one instrument or one voice; each is a track of the score.",
                "Part by part MIDI in the inspector plays, writes or deletes a single part.",
            ]
        ),
        (
            "A quick start",
            [
                "Draw a few notes, or take notes from another song, a MIDI file or ABC.",
                "Sing these notes hands the score to ACE Music; with no words the vocal part is left out.",
                "Few notes is fine: a sparse line leaves the engine room to arrange.",
            ]
        ),
        (
            "Checks",
            [
                "The checks list says what would spoil the take — a pitch out of range, two notes on one beat.",
                "Click a row to jump to the bar it is about.",
            ]
        ),
    ]

    private static let questions: [(String, String)] = [
        (
            "Why does it not sound like my notes?",
            "The engine sings the score it is given and arranges the rest, so a take is a new performance."
        ),
        (
            "Can I keep the take's notes?",
            "Yes: Transcribe to MIDI writes the take back as notes you can edit."
        ),
        (
            "Do I have to read music?",
            "No. The words view draws each line's melody as dots, and this sheet explains the rest."
        ),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(Loc.t("Notes help")).font(.title3.weight(.semibold))
                Spacer()
                Button(Loc.t("Done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(Self.sections, id: \.0) { title, lines in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(Loc.t(title)).font(.headline)
                            ForEach(lines, id: \.self) { line in
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text("•").foregroundStyle(A11y.secondary)
                                    Text(Loc.t(line)).fixedSize(horizontal: false, vertical: true)
                                }
                                .font(.callout)
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(Loc.t("Keys")).font(.headline)
                        ForEach(EditorCommand.allCases) { command in
                            HStack(spacing: 8) {
                                Text(command.key)
                                    .font(.system(size: 11, design: .monospaced))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(
                                        Color.primary.opacity(0.08),
                                        in: RoundedRectangle(cornerRadius: 4)
                                    )
                                    .frame(width: 62, alignment: .leading)
                                Text(Loc.t(command.label)).font(.callout)
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text(Loc.t("Questions")).font(.headline)
                        ForEach(Self.questions, id: \.0) { question, answer in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(Loc.t(question)).font(.callout.weight(.medium))
                                Text(Loc.t(answer))
                                    .font(.callout)
                                    .foregroundStyle(A11y.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: 560, height: 620)
    }
}
