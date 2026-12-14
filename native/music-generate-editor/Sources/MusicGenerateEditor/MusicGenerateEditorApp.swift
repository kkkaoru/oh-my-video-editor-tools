import AppKit
import MusicGenerateCore
import SwiftUI

@main
struct MusicGenerateEditorApp: App {
    @State private var model = AppModel()

    init() { DebugLaunch.applyBackgroundLaunch() }

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Project") { model.newProject() }
                    .keyboardShortcut("n")
            }
            CommandGroup(replacing: .appSettings) {
                Button("Engines and settings…") { model.showModels = true }
                    .keyboardShortcut(",", modifiers: [.command])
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
            CommandMenu("Edit clip") {
                Button("Split at the playhead") { model.splitSelectedClip() }
                    .keyboardShortcut("b")
                Button("Duplicate") { model.duplicateSelectedClip() }
                    .keyboardShortcut("d")
                Button("Delete") { model.deleteSelectedClip() }
                    .keyboardShortcut(.delete, modifiers: [])
                Divider()
                Button("Mute or unmute the lane") { model.toggleSelectedLaneMute() }
                    .keyboardShortcut("m", modifiers: [])
            }
        }
    }
}

/// A debug launch keeps the app out of the front.
///
/// Rebuilding and relaunching to look at a change would otherwise pull the window in front of
/// whatever the person is doing, every time. `launch-debug.sh` opens the app with `open -g`,
/// which does not activate it; the window is still created and `screencapture -l` can read it
/// even while another app is in front.
enum DebugLaunch {
    static var isBackground: Bool {
        CommandLine.arguments.contains("--background")
            || ProcessInfo.processInfo.environment["MGE_BACKGROUND"] == "1"
    }

    /// Makes this run an accessory: no Dock icon, and the window never takes the front.
    ///
    /// An accessory app does not activate itself, so a rebuild no longer pulls the window over
    /// whatever is in front. Nothing orders the window up either: raising it would cover the
    /// person's screen just as badly as focusing it. The window is still created and
    /// `screencapture -l` reads it, which is all a verification shot needs.
    static func applyBackgroundLaunch() {
        guard isBackground else { return }
        NSApplication.shared.setActivationPolicy(.accessory)
    }
}
