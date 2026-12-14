import MusicGenerateCore
import SwiftUI

/// The guide the "?" button opens: what each part of the screen is for, and the keys that do
/// the frequent jobs. Written as data so the two lists cannot drift apart from the buttons.
struct HelpView: View {
    @Environment(\.dismiss) private var dismiss

    private static let sections: [(String, [String])] = [
        (
            "Quick start",
            [
                "Describe the song on the left, or import a picture, a recording or a MIDI file.",
                "Press Generate song: ACE Music V1 Flash runs locally and writes the audio.",
                "Transcribe turns that audio into notes you can edit in the piano roll.",
                "Switch to Mix and drag the song, its stems or a file onto a lane.",
                "Export writes the mix, the stems, a REAPER project or a DAWproject.",
            ]
        ),
        (
            "The screen",
            [
                "Left: the library, with search, favourites, collections, tags and a 30-day trash.",
                "Middle: Notes (piano roll or sheet) and Mix (the timeline).",
                "Right: the inspector — engine, source, length, shape and the score.",
                "Bottom: the log, which shows every command the engine runs.",
            ]
        ),
        (
            "Timeline",
            [
                "Drag a clip to move it; drag its right edge in the clip editor to trim it.",
                "Magnet snaps edits to the beat grid, derived from the project tempo.",
                "Split, Duplicate, Mute and Warp live on the clip's menu and its buttons.",
                "M/S on a lane mute or solo it; the fader sets its level.",
                "The eight effects run per lane and are applied by the export too.",
            ]
        ),
        (
            "Notes",
            [
                "Notes are named as Logic Pro names them, so MIDI 60 reads C4.",
                "The playhead follows the music while it plays; click to seek anywhere.",
                "Play it in from a MIDI keyboard with the keyboard button.",
                "Fix length snaps the score to a whole number of bars.",
            ]
        ),
    ]

    private static let keys: [(String, String)] = [
        ("⌘Z / ⇧⌘Z", "Undo / redo"),
        ("Space", "Play the score"),
        ("⌥Space", "Play the mix"),
        ("← / →", "Back or forward one beat"),
        ("⇧← / ⇧→", "Back or forward one bar"),
        ("⌘S", "Save the project"),
        ("⌘R", "Generate the song"),
        ("⌘T", "Transcribe the audio to MIDI"),
        ("⌘B", "Split the clip at the playhead"),
        ("⌘D", "Duplicate the clip"),
        ("⌫", "Delete the clip"),
        ("M", "Mute or unmute the lane"),
        ("?", "This guide"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(Loc.t("How this works")).font(.title3.weight(.semibold))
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
                        ForEach(Self.keys, id: \.0) { key, job in
                            HStack(spacing: 8) {
                                Text(key)
                                    .font(.system(size: 11, design: .monospaced))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(
                                        Color.primary.opacity(0.08),
                                        in: RoundedRectangle(cornerRadius: 4))
                                Text(Loc.t(job)).font(.callout)
                            }
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: 520, height: 560)
    }
}
