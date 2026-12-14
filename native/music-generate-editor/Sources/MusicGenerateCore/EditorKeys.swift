/// What a key press does in the score editor.
///
/// One table serves both the handler and the cheat sheet, so a key can never be documented and
/// unbound, or bound and undocumented.
public enum EditorCommand: String, CaseIterable, Identifiable, Sendable {
    public var id: String { rawValue }

    case select
    case draw
    case erase
    case quantize
    case selectAll
    case duplicate
    case copy
    case paste
    case playPause
    case toStart

    /// The key that runs it, as the cheat sheet shows it.
    public var key: String {
        switch self {
        case .select: "V"
        case .draw: "B"
        case .erase: "E"
        case .quantize: "Q"
        case .selectAll: "⌘A"
        case .duplicate: "⌘D"
        case .copy: "⌘C"
        case .paste: "⌘V"
        case .playPause: "Space"
        case .toStart: "Home"
        }
    }

    /// What it does, in words the cheat sheet can translate.
    public var label: String {
        switch self {
        case .select: "Select"
        case .draw: "Draw"
        case .erase: "Erase"
        case .quantize: "Quantize"
        case .selectAll: "Select all"
        case .duplicate: "Duplicate"
        case .copy: "Copy the chosen notes"
        case .paste: "Paste at the playhead"
        case .playPause: "Play / pause"
        case .toStart: "Go to the start"
        }
    }

    /// The letter that runs it, when a letter does.
    public static func command(for key: Character) -> EditorCommand? {
        switch Character(key.lowercased()) {
        case "v": .select
        case "b": .draw
        case "e": .erase
        case "q": .quantize
        default: nil
        }
    }
}
