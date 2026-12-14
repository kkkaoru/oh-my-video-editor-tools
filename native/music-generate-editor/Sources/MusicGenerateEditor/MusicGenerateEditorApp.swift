import MusicGenerateCore
import SwiftUI

@main
struct MusicGenerateEditorApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Project") { model.newProject() }
                    .keyboardShortcut("n")
            }
            CommandGroup(after: .saveItem) {
                Button("Save") { model.save() }
                    .keyboardShortcut("s")
                Button("Export MIDI") { model.exportMIDI() }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
            }
            CommandMenu("Generate") {
                Button("Generate Song") { model.generate() }
                    .keyboardShortcut("r")
                Button("Transcribe to MIDI") { model.transcribe() }
                    .keyboardShortcut("t")
            }
        }
    }
}
