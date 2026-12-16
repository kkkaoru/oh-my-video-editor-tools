import MusicGenerateCore
import SwiftUI

/// The library window: saved songs on the left, the open song on the right.
struct ContentView: View {
    @Bindable var model: AppModel

    var body: some View {
        NavigationSplitView {
            ProjectListView(model: model)
                .navigationSplitViewColumnWidth(min: 220, ideal: 250)
        } detail: {
            if let project = model.project {
                EditorView(model: model, project: project)
            } else {
                ContentUnavailableView(
                    "No song selected",
                    systemImage: "waveform",
                    description: Text(
                        "Make a song with the plus button, then edit its notes or mix.")
                )
            }
        }
        .frame(minWidth: 1040, minHeight: 660)
        .alert("Model step failed", isPresented: failureBinding) {
            Button("OK") { model.activity = .idle }
        } message: {
            if case .failed(let message) = model.activity { Text(message) }
        }
    }

    private var failureBinding: Binding<Bool> {
        Binding(
            get: { if case .failed = model.activity { true } else { false } },
            set: { if !$0 { model.activity = .idle } }
        )
    }
}

/// The library: search, favourites, collections, tags and the trash, over one list.
struct ProjectListView: View {
    @Bindable var model: AppModel
    /// Bulk mode swaps single selection for a set, so several songs can be filed at once.
    @State private var bulk = false
    /// Cards read like an album shelf; the list is quicker to scan. Remembered between launches.
    @AppStorage("libraryShowsCards") private var cards = false
    /// Which page of the library is on screen, so a long list is read a page at a time.
    @State private var page = 0
    /// The day-range popover, opened from the calendar menu.
    @State private var showingDates = false
    /// The one song being listened to from the list; it lives on the model, so the editor's own
    /// transports can silence it and the whole window shows the same playing state.
    private var player: LibraryPlayer { model.libraryPlayer }
    private let pageSize = 40

    /// The songs on this page; the filter still decides what belongs to the list.
    private var pagedProjects: [Project] {
        LibraryQuery.page(model.visibleProjects, page: page, size: pageSize)
    }

    private var pageCount: Int {
        LibraryQuery.pageCount(model.visibleProjects.count, size: pageSize)
    }

    private var isDateFiltered: Bool { model.dateFrom != nil || model.dateTo != nil }

    /// A date picker cannot hold nothing, so an unset bound reads as today until it is picked.
    private var dateFromBinding: Binding<Date> {
        Binding(get: { model.dateFrom ?? Date() }, set: { model.dateFrom = $0 })
    }

    private var dateToBinding: Binding<Date> {
        Binding(get: { model.dateTo ?? Date() }, set: { model.dateTo = $0 })
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $model.filter) {
                ForEach(LibraryFilter.allCases) { filter in
                    Text(filter.label).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(8)
            .onChange(of: model.filter) { _, _ in
                model.collection = nil
                model.tag = nil
            }

            HStack(spacing: 6) {
                Picker("Order", selection: $model.sort) {
                    ForEach(LibrarySort.allCases) { sort in
                        Text(sort.label).tag(sort)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                Menu {
                    ForEach(LibraryDatePreset.allCases) { preset in
                        Button(preset.label) { model.applyDatePreset(preset) }
                    }
                    Divider()
                    Button(Loc.t("Pick the dates…")) { showingDates = true }
                    if isDateFiltered {
                        Button(Loc.t("Clear the dates")) { model.clearDateFilter() }
                    }
                } label: {
                    Label(Loc.t("Dates"), systemImage: "calendar")
                }
                .menuStyle(.borderlessButton)
                .controlSize(.small)
                .fixedSize()
                .accessibilityLabel(Loc.t("Dates"))
                if isDateFiltered {
                    Text("\(model.visibleProjects.count) / \(model.projects.count)")
                        .font(.caption)
                        .foregroundStyle(A11y.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 8)
            .popover(isPresented: $showingDates) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(Loc.t("Dates")).font(.headline)
                    DatePicker(
                        Loc.t("From"), selection: dateFromBinding, displayedComponents: .date)
                    DatePicker(Loc.t("To"), selection: dateToBinding, displayedComponents: .date)
                    HStack {
                        Button(Loc.t("Clear the dates")) { model.clearDateFilter() }
                        Spacer()
                        Button(Loc.t("Done")) { showingDates = false }
                    }
                }
                .padding(14)
                .frame(width: 260)
            }

            Group {
                if cards {
                    cardGrid
                } else {
                    List(selection: listSelection) {
                        if model.filter == .all, !model.collections.isEmpty || !model.tags.isEmpty {
                            Section("Filed under") {
                                ForEach(model.collections, id: \.self) { name in
                                    chip(
                                        name, symbol: "square.stack",
                                        active: model.collection == name
                                    ) {
                                        model.collection = model.collection == name ? nil : name
                                    }
                                }
                                ForEach(model.tags, id: \.self) { name in
                                    chip(name, symbol: "tag", active: model.tag == name) {
                                        model.tag = model.tag == name ? nil : name
                                    }
                                }
                            }
                        }
                        Section(model.filter.label) {
                            ForEach(pagedProjects) { project in
                                row(project)
                            }
                        }
                    }
                }
            }
            .searchable(text: $model.search, placement: .sidebar, prompt: "Title, prompt, tag")
            if bulk {
                bulkBar
            }
        }
        .toolbar {
            ToolbarItem {
                Button {
                    bulk.toggle()
                    if !bulk { model.selectedProjects = [] }
                } label: {
                    Label("Select", systemImage: bulk ? "checkmark.circle.fill" : "checklist")
                }
                .help("Pick several songs and file them together")
            }
            ToolbarItem {
                Button {
                    cards.toggle()
                } label: {
                    Label("Cards", systemImage: cards ? "square.grid.2x2.fill" : "square.grid.2x2")
                }
                .help(cards ? "Show the songs as a list" : "Show the songs as cards")
            }
            ToolbarItem {
                Button {
                    model.newProject()
                } label: {
                    Label("New song", systemImage: "plus")
                }
                .help("Start a new song")
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                if player.playingID != nil {
                    playerBar
                }
                footer
            }
        }
    }

    /// The shelf: every song as a card with its cover, so the library reads at a glance.
    private var cardGrid: some View {
        ScrollView {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 132), spacing: 10)],
                spacing: 10
            ) {
                ForEach(pagedProjects) { project in
                    card(project)
                }
            }
            .padding(8)
        }
    }

    private func card(_ project: Project) -> some View {
        let selected = model.selection == project.id
        return Button {
            if bulk {
                model.selectedProjects.formSymmetricDifference([project.id])
            } else {
                model.open(project.id)
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                thumbnail(project, side: 132)
                Text(project.title).font(.caption).lineLimit(1)
                styleTags(project, compact: true)
                Text(subtitle(project))
                    .font(.caption2)
                    .foregroundStyle(A11y.secondary)
                    .lineLimit(1)
            }
            .padding(4)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.03))
            )
        }
        .buttonStyle(.plain)
        // Outside the card's own button, because a button drawn inside another button's label
        // never receives the click.
        .overlay(alignment: .bottomTrailing) {
            if let url = model.audioURL(for: project) {
                Button {
                    if !(player.playingID == project.id && player.isPlaying) {
                        model.pausePlayback(except: .library)
                    }
                    player.toggle(project.id, url: url)
                } label: {
                    Image(
                        systemName: player.playingID == project.id && player.isPlaying
                            ? "pause.circle.fill" : "play.circle.fill"
                    )
                    .font(.title2)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.5))
                }
                .buttonStyle(.plain)
                .help("Listen")
                .padding(6)
            }
        }
        .contextMenu {
            if project.library.isTrashed {
                Button("Put back") { model.restore(project.id) }
                Button("Delete now", role: .destructive) { model.emptyTrash(project.id) }
            } else {
                Button("Add to a collection…") { addToCollection(project.id) }
                Button("Add a tag…") { addTag(project.id) }
                Button(Loc.t("New song with these settings")) { model.reuse(project.id) }
                Divider()
                downloadMenu(project.id)
                Divider()
                Button("Move to trash", role: .destructive) { model.trash(project.id) }
            }
        }
    }

    /// Single selection opens a song; bulk selection fills a set instead.
    private var listSelection: Binding<Set<UUID>> {
        if bulk {
            return Binding(
                get: { model.selectedProjects },
                set: { model.selectedProjects = $0 })
        }
        return Binding(
            get: { model.selection.map { [$0] } ?? [] },
            set: { model.open($0.first) })
    }

    /// What can be done to the whole selection at once.
    private var bulkBar: some View {
        HStack(spacing: 8) {
            Text("\(model.selectedProjects.count) selected")
                .font(.caption)
            Spacer()
            Button {
                model.bulkFavourite(true)
            } label: {
                Image(systemName: "star")
            }
            .help("Favourite them all")
            Button {
                if let name = ask("Tag them all", placeholder: "lo-fi, drums") {
                    model.bulkTag(name)
                }
            } label: {
                Image(systemName: "tag")
            }
            .help("Tag them all")
            Button {
                if let name = ask("Put them in a collection", placeholder: "Album name") {
                    model.bulkCollection(name)
                }
            } label: {
                Image(systemName: "square.stack")
            }
            .help("Put them in one collection")
            Button {
                model.bulkDrawCovers()
            } label: {
                Image(systemName: "photo")
            }
            .help(Loc.t("Draw a cover for each"))
            .accessibilityLabel(Loc.t("Draw a cover for each"))
            Button {
                model.bulkSuggestTitles()
            } label: {
                Image(systemName: "wand.and.stars")
            }
            .help(Loc.t("Name them from their words"))
            .accessibilityLabel(Loc.t("Name them from their words"))
            if !model.bulkTitleUndo.isEmpty {
                Button {
                    model.undoBulkTitles()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .help(Loc.t("Put the old names back"))
                .accessibilityLabel(Loc.t("Put the old names back"))
            }
            Button(role: .destructive) {
                model.bulkTrash()
            } label: {
                Image(systemName: "trash")
            }
            .help("Move them to the trash")
            .disabled(model.selectedProjects.isEmpty)
        }
        .buttonStyle(.borderless)
        .padding(8)
        .background(.bar)
    }

    /// One text field in an alert, for the bulk tag and collection names.
    private func ask(_ title: String, placeholder: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.placeholderString = placeholder
        alert.accessoryView = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return field.stringValue
    }

    /// The one line that says what is playing, with its shape to click through.
    private var playerBar: some View {
        let song = model.projects.first { $0.id == player.playingID }
        return HStack(spacing: 8) {
            Button {
                if !player.isPlaying { model.pausePlayback(except: .library) }
                player.isPlaying ? player.pause() : player.resume()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
            }
            .buttonStyle(.borderless)
            .help(Loc.t("Play this song"))
            .accessibilityLabel(Loc.t("Play this song"))
            Button {
                player.stop()
            } label: {
                Image(systemName: "stop.fill")
            }
            .buttonStyle(.borderless)
            .disabled(!player.isPlaying)
            .help(Loc.t("Stop the library playback and go back to the start"))
            .accessibilityLabel(Loc.t("Stop the library playback and go back to the start"))
            Text(song?.title ?? "")
                .font(.caption)
                .lineLimit(1)
            GeometryReader { geometry in
                Canvas { context, size in
                    let step = player.peaks.isEmpty ? 1 : size.width / CGFloat(player.peaks.count)
                    var path = Path()
                    for (index, peak) in player.peaks.enumerated() {
                        let height = max(1, CGFloat(peak) * size.height)
                        let x = CGFloat(index) * step
                        path.addRect(
                            CGRect(
                                x: x, y: (size.height - height) / 2, width: max(1, step - 1),
                                height: height))
                    }
                    let played = player.duration > 0 ? player.position / player.duration : 0
                    context.fill(path, with: .color(.secondary.opacity(0.5)))
                    context.drawLayer { layer in
                        layer.clip(
                            to: Path(
                                CGRect(
                                    x: 0, y: 0, width: size.width * played,
                                    height: size.height)))
                        layer.fill(path, with: .color(.accentColor))
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { point in
                    guard geometry.size.width > 0 else { return }
                    player.seek(toFraction: point.x / geometry.size.width)
                }
            }
            .frame(height: 18)
            Text(player.timeText)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(A11y.secondary)
            Button {
                player.stop()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }

    private var footer: some View {
        HStack(spacing: 6) {
            if !model.runtimeReady {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(A11y.warning)
                Text(model.paths.location)
                    .lineLimit(2)
            } else {
                Text("\(model.visibleProjects.count) of \(model.projects.count) songs")
            }
            Spacer()
            if pageCount > 1 {
                Button {
                    page = max(0, page - 1)
                } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.borderless)
                .disabled(page <= 0)
                Text("\(min(page, pageCount - 1) + 1) / \(pageCount)")
                    .font(.caption2.monospacedDigit())
                Button {
                    page = min(pageCount - 1, page + 1)
                } label: {
                    Image(systemName: "chevron.right")
                }
                .buttonStyle(.borderless)
                .disabled(page >= pageCount - 1)
            }
            if model.filter == .trash, model.trashCount > 0 {
                Button("Empty") { model.emptyTrash() }
                    .help("Delete every song in the trash now")
            }
        }
        .font(.caption2)
        .foregroundStyle(A11y.secondary)
        .padding(8)
    }

    private func chip(
        _ name: String, symbol: String, active: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(name, systemImage: symbol)
                .font(.caption)
                .foregroundStyle(active ? Color.accentColor : .primary)
        }
        .buttonStyle(.plain)
        .tag(name)
    }

    private func row(_ project: Project) -> some View {
        HStack(spacing: 8) {
            // The song's own cover, or a swatch in the colour its title always draws, so a song
            // is recognised before its name is read.
            thumbnail(project)
            VStack(alignment: .leading, spacing: 2) {
                Text(project.title).lineLimit(1)
                styleTags(project)
                Text(subtitle(project))
                    .font(.caption)
                    .foregroundStyle(A11y.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if let url = model.audioURL(for: project) {
                Button {
                    if !(player.playingID == project.id && player.isPlaying) {
                        model.pausePlayback(except: .library)
                    }
                    player.toggle(project.id, url: url)
                } label: {
                    Image(
                        systemName: player.playingID == project.id && player.isPlaying
                            ? "pause.circle.fill" : "play.circle")
                }
                .buttonStyle(.borderless)
                .help("Listen")
            }
            Button {
                model.toggleFavourite(project.id)
            } label: {
                Image(systemName: project.library.favourite ? "star.fill" : "star")
                    .foregroundStyle(project.library.favourite ? A11y.star : A11y.secondary)
            }
            .buttonStyle(.borderless)
            .help("Favourite")
        }
        .tag(project.id)
        .contextMenu {
            if project.library.isTrashed {
                Button("Put back") { model.restore(project.id) }
                Button("Delete now", role: .destructive) { model.emptyTrash(project.id) }
            } else {
                Button("Add to a collection…") { addToCollection(project.id) }
                Button("Add a tag…") { addTag(project.id) }
                Button(Loc.t("New song with these settings")) { model.reuse(project.id) }
                Divider()
                downloadMenu(project.id)
                Divider()
                Button("Move to trash", role: .destructive) { model.trash(project.id) }
            }
        }
    }

    /// The song's style as pills. A card is 132 wide, so it gets one pill and no count.
    @ViewBuilder
    private func styleTags(_ project: Project, compact: Bool = false) -> some View {
        let pills = StyleTags.pills(from: project.prompt, max: compact ? 1 : 4)
        if !pills.shown.isEmpty {
            HStack(spacing: 4) {
                ForEach(pills.shown, id: \.self) { tag in
                    Text(tag)
                        .font(.system(size: 10))
                        .lineLimit(1)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                }
                if pills.hidden > 0 {
                    Text("+\(pills.hidden)")
                        .font(.system(size: 10))
                        .foregroundStyle(A11y.secondary)
                }
            }
            // Without a bound the pills widen the whole card and its title wraps.
            .frame(maxWidth: compact ? 124 : .infinity, alignment: .leading)
            .clipped()
        }
    }

    private func thumbnail(_ project: Project, side: CGFloat = 34) -> some View {
        let palette = CoverStudio.Palette.forTitle(project.title)
        return Group {
            if let url = model.coverURL(for: project), let image = NSImage(contentsOf: url) {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                LinearGradient(
                    colors: [shade(palette.top), shade(palette.bottom)],
                    startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: side > 40 ? 7 : 5))
    }

    private func shade(_ rgb: (Double, Double, Double)) -> Color {
        Color(red: rgb.0, green: rgb.1, blue: rgb.2)
    }

    private func subtitle(_ project: Project) -> String {
        let state =
            project.audioFile == nil ? "no audio" : (project.transcribed ? "notes" : "audio only")
        var parts = [state]
        if let collection = project.library.collections.first { parts.append(collection) }
        if !project.library.tags.isEmpty {
            parts.append(project.library.tags.prefix(2).joined(separator: " · "))
        }
        parts.append(project.modifiedAt.formatted(date: .abbreviated, time: .shortened))
        return parts.joined(separator: " · ")
    }

    private func addTag(_ id: UUID) {
        let alert = NSAlert()
        alert.messageText = "Tag this song"
        alert.informativeText = "Tags are searchable from the field above."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.placeholderString = "lo-fi, drums, work in progress"
        alert.accessoryView = field
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            for name in field.stringValue.split(separator: ",") {
                model.addTag(String(name), to: id)
            }
        }
    }

    /// Download straight from the library: the same three formats the editor exports, and the
    /// chosen one is remembered for the next song.
    @ViewBuilder
    private func downloadMenu(_ id: UUID) -> some View {
        Menu(Loc.t("Download")) {
            ForEach(ExportFormat.allCases) { format in
                Button {
                    model.download(id, as: format)
                } label: {
                    Text("\(format.label) — \(format.detail)")
                }
            }
        }
    }

    private func addToCollection(_ id: UUID) {
        let alert = NSAlert()
        alert.messageText = "Put this song in a collection"
        alert.informativeText = "A collection groups songs, like an album."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.placeholderString = "Album name"
        alert.accessoryView = field
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            model.addToCollection(field.stringValue, id: id)
        }
    }
}
