import MusicGenerateCore
import SwiftUI

/// The score read as sheet music: one staff per track, note heads where the notes are, bar lines
/// on the beat, and the pitch printed beside each bar. It is a reading view — editing happens in
/// the piano roll — so a singer can check what will be sung.
struct SheetView: View {
    let score: Score
    let trackID: UUID?
    let lyrics: String
    let sections: [SongSection]

    private let rowHeight: CGFloat = 52
    private let gutter: CGFloat = 46

    private var track: Track? {
        score.tracks.first { $0.id == trackID } ?? score.tracks.first
    }

    var body: some View {
        ScrollView([.horizontal, .vertical]) {
            VStack(alignment: .leading, spacing: 0) {
                if !sections.isEmpty { ribbon }
                if let track {
                    staff(track)
                    Divider().padding(.vertical, 8)
                    words
                } else {
                    ContentUnavailableView(
                        "No notes yet", systemImage: "music.note.list",
                        description: Text("Import MIDI or ABC, or draw notes in the piano roll.")
                    )
                    .frame(width: 520, height: 260)
                }
            }
            .padding(16)
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    /// The form: one chip per named section, in bar order, so the shape of the song is visible.
    private var ribbon: some View {
        HStack(spacing: 6) {
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 1) {
                    Text(section.name).font(.caption.bold())
                    Text("\(section.startBar)–\(section.endBar)")
                        .font(.system(size: 9).monospacedDigit())
                        .foregroundStyle(A11y.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.accentColor.opacity(0.14)))
            }
        }
        .padding(.bottom, 6)
    }

    /// One staff: five lines, a treble clef, a note head per note, bar lines every four beats.
    private func staff(_ track: Track) -> some View {
        let bars = max(1, score.barCount)
        let barWidth: CGFloat = 84
        let width = CGFloat(bars) * barWidth
        return VStack(alignment: .leading, spacing: 4) {
            Text(
                "\(track.name) · \(score.tempoBPM, format: .number.precision(.fractionLength(0))) BPM · \(track.notes.count) notes"
            )
            .font(.caption)
            .foregroundStyle(A11y.secondary)
            chordRow(bars: bars, barWidth: barWidth)
            ZStack(alignment: .topLeading) {
                // Staff lines.
                ForEach(0..<5, id: \.self) { line in
                    Rectangle()
                        .fill(A11y.secondary.opacity(0.35))
                        .frame(width: width, height: 0.8)
                        .offset(y: 6 + CGFloat(line) * 8)
                }
                // Bar lines and their numbers.
                ForEach(0...bars, id: \.self) { bar in
                    Rectangle()
                        .fill(A11y.secondary.opacity(0.45))
                        .frame(width: bar == 0 || bar == bars ? 1.2 : 0.7, height: 40)
                        .offset(x: CGFloat(bar) * barWidth, y: 2)
                    if bar < bars {
                        Text("\(bar + 1)")
                            .font(.system(size: 8))
                            .foregroundStyle(A11y.secondary)
                            .offset(x: CGFloat(bar) * barWidth + 3, y: -4)
                    }
                }
                // Note heads, placed by pitch on the staff.
                ForEach(track.notes) { note in
                    noteHead(note, barWidth: barWidth)
                }
                Text("𝄞")
                    .font(.system(size: 30))
                    .offset(x: 4, y: 2)
            }
            .frame(width: width + 2, height: rowHeight, alignment: .topLeading)
            .overlay(alignment: .topLeading) { pitchLabels(track, width: width) }
        }
    }

    /// The harmony above the staff, one symbol per bar where a chord starts.
    private func chordRow(bars: Int, barWidth: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(0..<bars, id: \.self) { bar in
                if let chord = score.chords[bar] {
                    Text(chord)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .offset(x: CGFloat(bar) * barWidth + 3, y: 0)
                }
            }
        }
        .frame(width: CGFloat(bars) * barWidth, height: 14, alignment: .topLeading)
        .accessibilityLabel(score.chords.isEmpty ? "No chords" : "Chords")
    }

    /// A note head plus its stem, at the vertical position its pitch has on the staff.
    private func noteHead(_ note: Note, barWidth: CGFloat) -> some View {
        let beats = Double(note.start) / Double(score.ppq)
        let x = CGFloat(beats) / 4 * barWidth
        let y = staffY(for: note.pitch)
        return VStack(spacing: 0) {
            Capsule()
                .fill(Color.accentColor)
                .frame(width: 7, height: 5)
            Rectangle()
                .fill(Color.accentColor)
                .frame(width: 1, height: 12)
        }
        .offset(x: x, y: y - 10)
    }

    /// Where a pitch sits inside the staff: the top line is B4, a line every two semitones.
    private func staffY(for pitch: Int) -> CGFloat {
        let top = 71.0  // B4
        let steps = (top - Double(pitch)) / 2
        return 6 + CGFloat(steps) * 8
    }

    private func pitchLabels(_ track: Track, width: CGFloat) -> some View {
        let pitches = Set(track.notes.map(\.pitch)).sorted(by: >)
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(pitches, id: \.self) { pitch in
                Text(Pitch.name(for: pitch))
                    .font(.system(size: 8))
                    .foregroundStyle(A11y.secondary)
                    .offset(y: max(0, staffY(for: pitch) - 5))
            }
        }
        .frame(width: gutter, alignment: .leading)
        .offset(x: -gutter)
        .frame(width: width, alignment: .leading)
    }

    /// The words under the staff, each line against the bars it is sung over.
    private var words: some View {
        let rows = Lyrics.rows(lyrics, bars: score.barCount)
        return VStack(alignment: .leading, spacing: 6) {
            Text("Words").font(.caption).foregroundStyle(A11y.secondary)
            if rows.isEmpty {
                Text(
                    "No lyrics yet: the song is instrumental, or the words are still to be written."
                )
                .font(.caption)
                .foregroundStyle(A11y.secondary)
            }
            ForEach(rows) { row in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(row.barLabel)
                        .font(.system(size: 9).monospacedDigit())
                        .foregroundStyle(A11y.secondary)
                        .frame(width: 74, alignment: .leading)
                    Text(row.text)
                }
                .font(.callout)
            }
        }
    }
}
