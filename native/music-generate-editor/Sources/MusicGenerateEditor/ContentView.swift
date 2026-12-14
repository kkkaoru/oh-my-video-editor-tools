import MusicGenerateCore
import SwiftUI

/// The library window: saved projects on the left, the open song on the right.
struct ContentView: View {
    @Bindable var model: AppModel

    var body: some View {
        NavigationSplitView {
            ProjectListView(model: model)
                .navigationSplitViewColumnWidth(min: 200, ideal: 240)
        } detail: {
            if let project = model.project {
                EditorView(model: model, project: project)
            } else {
                ContentUnavailableView(
                    "No project selected",
                    systemImage: "waveform",
                    description: Text(
                        "Make a song with the plus button, then transcribe it to MIDI.")
                )
            }
        }
        .frame(minWidth: 980, minHeight: 620)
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

struct ProjectListView: View {
    @Bindable var model: AppModel

    var body: some View {
        List(selection: Binding(get: { model.selection }, set: { model.open($0) })) {
            Section("Projects") {
                ForEach(model.projects) { project in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(project.title).lineLimit(1)
                        Text(subtitle(project)).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .tag(project.id)
                    .contextMenu {
                        Button("Delete", role: .destructive) { model.delete(project.id) }
                    }
                }
            }
        }
        .toolbar {
            ToolbarItem {
                Button {
                    model.newProject()
                } label: {
                    Label("New project", systemImage: "plus")
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if !model.runtimeReady {
                Text("Runtime incomplete: \(model.paths.missingPieces.joined(separator: ", "))")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .padding(8)
            }
        }
    }

    private func subtitle(_ project: Project) -> String {
        let state =
            project.audioFile == nil ? "no audio" : (project.transcribed ? "MIDI" : "audio only")
        return "\(state) · \(project.modifiedAt.formatted(date: .abbreviated, time: .shortened))"
    }
}
