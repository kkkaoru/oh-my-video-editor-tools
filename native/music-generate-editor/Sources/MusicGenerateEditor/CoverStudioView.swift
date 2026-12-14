import AppKit
import CoreGraphics
import MusicGenerateCore
import SwiftUI

/// The cover studio: the cover large on the left, every design in a grid, the words on the right.
///
/// The picture shown is the one the file gets — both go through `CoverStudio.image` — so what is
/// seen before Save is what is saved. Turning the caption off draws the colour field alone, which
/// is how a design is judged without its words.
struct CoverStudioView: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var layout: CoverStudio.Layout
    @State private var face: CoverStudio.Face
    @State private var artist: String
    @State private var withCaption = true
    @State private var preview: CGImage?
    @State private var gallery: [String: CGImage] = [:]

    init(model: AppModel) {
        self.model = model
        _layout = State(initialValue: model.coverLayout)
        _face = State(initialValue: model.coverFace)
        _artist = State(initialValue: model.artistName)
    }

    private var caption: CoverStudio.Caption {
        guard let song = model.project else { return CoverStudio.Caption(title: "") }
        return CoverStudio.caption(
            for: song.title, artist: artist, createdAt: song.createdAt,
            line: song.prompt, withCaption: withCaption)
    }

    private var palette: CoverStudio.Palette {
        CoverStudio.Palette.forTitle(model.project?.title ?? "")
    }

    /// Everything the picture is drawn from, so it is redrawn when any of it changes.
    private var previewKey: String {
        let song = model.project
        return [
            layout.id, face.rawValue, artist, "\(withCaption)",
            song?.title ?? "", song?.prompt ?? "",
        ].joined(separator: "|")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(Loc.t("Cover studio")).font(.title3).bold()
                Spacer()
                Button(Loc.t("Close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            Text(Loc.t("What is shown here is the file that is saved."))
                .font(.caption)
                .foregroundStyle(A11y.secondary)
            HStack(alignment: .top, spacing: 16) {
                previewPane
                ScrollView { controls }.frame(width: 340)
            }
        }
        .padding(16)
        .frame(minWidth: 760, minHeight: 580)
        .task(id: previewKey) { draw() }
    }

    private var previewPane: some View {
        VStack(spacing: 10) {
            Group {
                if let preview {
                    Image(decorative: preview, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(1, contentMode: .fit)
                        .accessibilityLabel(Loc.t("The cover as it will be saved"))
                } else {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(.quaternary)
                        .aspectRatio(1, contentMode: .fit)
                        .overlay {
                            Text(Loc.t("Open a song to draw its cover."))
                                .foregroundStyle(A11y.secondary)
                        }
                }
            }
            .frame(maxWidth: 420)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            Toggle(Loc.t("Caption"), isOn: $withCaption)
                .toggleStyle(.switch)
                .help(Loc.t("Off shows the design without its words"))
                .accessibilityLabel(Loc.t("Caption"))
            Button {
                model.coverLayout = layout
                model.coverFace = face
                model.artistName = artist
                model.drawCover(withCaption: withCaption)
                dismiss()
            } label: {
                Label(Loc.t("Save the cover"), systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.project == nil)
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(Loc.t("Design")).font(.headline)
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 66), spacing: 8)], spacing: 8
            ) {
                ForEach(CoverStudio.Layout.all) { design in
                    Button {
                        layout = design
                    } label: {
                        VStack(spacing: 4) {
                            if let thumb = gallery[design.id] {
                                Image(decorative: thumb, scale: 1)
                                    .resizable()
                                    .interpolation(.high)
                                    .aspectRatio(1, contentMode: .fit)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                            } else {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(.quaternary)
                                    .aspectRatio(1, contentMode: .fit)
                            }
                            Text(design.label)
                                .font(.caption2)
                                .foregroundStyle(design == layout ? A11y.accent : A11y.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Loc.t(design.label))
                    .accessibilityAddTraits(design == layout ? [.isSelected] : [])
                }
            }
            Text(Loc.t("Type")).font(.headline)
            Picker(Loc.t("Type"), selection: $face) {
                ForEach(CoverStudio.Face.allCases) { named in
                    Text(named.label).tag(named)
                }
            }
            .labelsHidden()
            Text(Loc.t("Who it is by")).font(.headline)
            TextField(Loc.t("Who it is by"), text: $artist)
                .accessibilityLabel(Loc.t("Who it is by"))
            Text(Loc.t("The title, the year and the style line come from the song itself."))
                .font(.caption)
                .foregroundStyle(A11y.secondary)
        }
    }

    /// Draws the big preview and the thumbnails of every design, from the same drawing the file
    /// gets. Fifteen thumbnails at 120 points cost a few milliseconds, so they are drawn together
    /// with the preview instead of being cached against a key.
    private func draw() {
        guard model.project != nil else {
            preview = nil
            gallery = [:]
            return
        }
        preview = try? CoverStudio.image(
            caption, layout: layout, face: face, palette: palette, size: 700)
        var drawn: [String: CGImage] = [:]
        for design in CoverStudio.Layout.all {
            if let thumb = try? CoverStudio.image(
                caption, layout: design, face: face, palette: palette, size: 120)
            {
                drawn[design.id] = thumb
            }
        }
        gallery = drawn
    }
}
