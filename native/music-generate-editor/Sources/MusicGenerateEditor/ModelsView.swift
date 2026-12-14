import MusicGenerateCore
import SwiftUI

/// The engines and the app's own settings in one place: what each engine needs, whether it is
/// there, and where its weights live, beside the choices that outlive a song.
///
/// Nothing here touches the runtime volume until a check is asked for, so opening this does not
/// raise a removable-volume prompt.
struct ModelsView: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var chosen: GenerationBackend = .aceMusicFlash
    @State private var token = ""
    @State private var tokenMessage: String?
    /// The prompt helper: whether it is there, and an idea run through it to see the prompt it writes.
    @State private var promptReady: Bool?
    @State private var idea = ""
    @State private var written: String?
    @State private var writing = false
    /// What the machine has left, read when the screen opens and on every check.
    @State private var meters: SystemMeters?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(Loc.t("Engines and settings"))
                    .font(.headline)
                Spacer()
                Button(Loc.t("Check again")) {
                    model.probeEngines()
                    meters = SystemMeters.read(modelRoot: model.paths.models)
                }
                .help(Loc.t("Ask the interpreter which engines it can run"))
                Button(Loc.t("Done")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
            Divider()
            HStack(alignment: .top, spacing: 0) {
                List(GenerationBackend.allCases, selection: $chosen) { backend in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(backend.label)
                        Text(summary(of: backend))
                            .font(.caption)
                            .foregroundStyle(
                                status(of: backend)?.isAvailable == true ? .secondary : A11y.warning
                            )
                    }
                    .tag(backend)
                }
                .frame(width: 240)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        engineDetail
                        Divider()
                        settings
                    }
                    .padding(14)
                }
            }
        }
        .frame(width: 640, height: 460)
        // Only reading free space, never the volume's contents, so no removable-volume prompt.
        .onAppear { meters = SystemMeters.read(modelRoot: model.paths.models) }
    }

    /// The machine's own figures: a render that runs out of memory or disk fails late, so the room
    /// left is shown before a song is started rather than after it breaks.
    @ViewBuilder private var machineRow: some View {
        if let meters {
            LabeledContent(Loc.t("This Mac")) {
                Text(metersText(meters))
                    .font(.caption)
                    .foregroundStyle(meters.isTight ? A11y.warning : A11y.secondary)
            }
            if meters.isTight {
                Text(Loc.t("Little room left — a long render may fail"))
                    .font(.caption)
                    .foregroundStyle(A11y.warning)
            }
        }
    }

    private func metersText(_ meters: SystemMeters) -> String {
        var text = Loc.t("Memory") + String(format: " %.0f%%", meters.memoryUsed * 100)
        if let free = meters.diskFree {
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file
            text += " · " + formatter.string(fromByteCount: free) + " " + Loc.t("free for models")
        }
        return text
    }

    private var engineDetail: some View {
        let state = status(of: chosen)
        let ready = state?.isAvailable == true
        return VStack(alignment: .leading, spacing: 8) {
            Text(chosen.label).font(.title3).bold()
            Text(chosen.detail).font(.callout).foregroundStyle(A11y.secondary)
            Label(
                ready ? Loc.t("Ready to generate") : summary(of: chosen),
                systemImage: ready ? "checkmark.circle" : "exclamationmark.triangle"
            )
            .foregroundStyle(ready ? A11y.secondary : A11y.warning)
            if state != nil, !ready {
                Text(
                    Loc.t(
                        "An engine that is not installed is shown here instead of being offered for a run."
                    )
                )
                .font(.caption)
                .foregroundStyle(A11y.secondary)
            }
            Text(Loc.t("Its weights live under") + " " + model.paths.models.path)
                .font(.caption)
                .textSelection(.enabled)
                .foregroundStyle(A11y.secondary)
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(Loc.t("Settings")).font(.headline)
            LabeledContent(Loc.t("Language")) {
                Picker("", selection: $model.uiLanguage) {
                    ForEach(Language.allCases, id: \.self) { language in
                        Text(language.label).tag(language)
                    }
                }
                .labelsHidden()
                .frame(width: 160)
            }
            machineRow
            LabeledContent(Loc.t("Who it is by")) {
                TextField("", text: $model.artistName).frame(width: 160)
            }
            LabeledContent(Loc.t("Export as")) {
                Picker("", selection: $model.exportFormat) {
                    ForEach(ExportFormat.allCases, id: \.self) { format in
                        Text(format.label).tag(format)
                    }
                }
                .labelsHidden()
                .frame(width: 160)
            }
            assistantSection
            LabeledContent(Loc.t("Hugging Face token")) {
                HStack(spacing: 6) {
                    SecureField("", text: $token).frame(width: 160)
                    Button(Loc.t("Save")) { save() }
                    if model.hasHFToken {
                        Button(Loc.t("Forget")) { save(clear: true) }
                    }
                }
            }
            if let tokenMessage {
                Text(tokenMessage).font(.caption).foregroundStyle(A11y.secondary)
            }
            LabeledContent(Loc.t("Engine folder")) {
                HStack(spacing: 6) {
                    Text(model.paths.location)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.head)
                    Button(Loc.t("Choose…")) { model.chooseRuntimeFolder() }
                }
            }
        }
    }

    /// The prompt helper on its own: the small local model that writes a caption from an idea,
    /// with a box to try it. Nothing is read until 確認 is pressed, so the page stays quiet.
    private var assistantSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent(Loc.t("Prompt helper")) {
                HStack(spacing: 6) {
                    Text(promptState)
                        .font(.caption)
                        .foregroundStyle(promptReady == false ? A11y.warning : A11y.secondary)
                    Button(Loc.t("Check")) {
                        Task { promptReady = await model.promptModelReady }
                    }
                }
            }
            Text(model.paths.models.appending(path: "prompt-lm").path)
                .font(.caption)
                .foregroundStyle(A11y.secondary)
                .lineLimit(1)
                .truncationMode(.head)
            HStack(spacing: 6) {
                TextField(Loc.t("Describe the song in a sentence or two"), text: $idea)
                    .textFieldStyle(.roundedBorder)
                Button(Loc.t("Try it")) {
                    writing = true
                    written = nil
                    Task {
                        written = await model.tryPrompt(idea)
                        writing = false
                    }
                }
                .disabled(writing || idea.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if writing {
                Text(Loc.t("Writing…")).font(.caption).foregroundStyle(A11y.secondary)
            }
            if let written {
                Text(written)
                    .font(.callout)
                    .textSelection(.enabled)
            }
        }
    }

    private var promptState: String {
        switch promptReady {
        case .none: Loc.t("Not checked yet")
        case .some(true): Loc.t("Ready to write")
        case .some(false): Loc.t("Not installed yet")
        }
    }

    /// The token is typed here and goes straight to the file the engine reads, so it is never
    /// kept in published state or in a log.
    private func save(clear: Bool = false) {
        let message = model.saveHFToken(clear ? nil : token)
        tokenMessage =
            message ?? Loc.t(clear ? "The token is forgotten" : "The token is saved for downloads")
        if message == nil { token = "" }
    }

    /// The probed state, or nothing yet: opening this page must not read the runtime volume,
    /// because that is what raises the removable-volume prompt.
    private func status(of backend: GenerationBackend) -> BackendStatus? {
        model.probedStatuses.first { $0.backend == backend }
    }

    private func summary(of backend: GenerationBackend) -> String {
        status(of: backend)?.summary ?? Loc.t("Not checked yet")
    }
}
