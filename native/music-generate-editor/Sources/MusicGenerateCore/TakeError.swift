import Foundation

/// Why a generation failed, as a person can read it.
///
/// The engine reports its own words (English, technical: a missing module, a full disk, a
/// cancelled run). This turns such a text into a one-line title and one line of advice, and
/// always keeps the raw text beside them, so nothing the engine said is lost.
///
/// Pure: the title and the advice are English keys for `Loc.t`, translated where they are shown.
public struct TakeError: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case notInstalled
        case noSpace
        case outOfMemory
        case cancelled
        case noAudio
        case unknown
    }

    public var kind: Kind
    public var title: String
    public var advice: String
    /// The text the engine wrote, kept for the detail fold and for a bug report.
    public var raw: String

    /// False for a text no rule knows: the screen shows the raw text itself.
    public var known: Bool { kind != .unknown }

    /// One rule per kind, first match wins: a missing module that also mentions memory must read
    /// as a missing module, so the specific causes come before the general ones.
    private static let rules: [(kind: Kind, needles: [String], title: String, advice: String)] = [
        (
            .notInstalled,
            [
                "is not installed here", "does not import from the venv", "no module named",
                "not installed",
            ],
            "The engine is not installed",
            "Install it in the runtime folder, then press Check."
        ),
        (
            .noSpace,
            ["no space left", "disk is full", "not enough free space"],
            "There is no room left to write the song",
            "Free space on the models volume, then generate again."
        ),
        (
            .outOfMemory,
            [
                "out of memory", "failed to allocate", "insufficient memory",
                "cannot allocate memory",
            ],
            "The Mac ran out of memory",
            "Close what you are not using, or choose a smaller model."
        ),
        (
            .cancelled,
            ["cancelled", "canceled", "cancellationerror"],
            "The generation was stopped",
            "Press Generate song to start it again."
        ),
        (
            .noAudio,
            ["no music.wav", "no midi was written", "empty generated audio"],
            "The engine finished without writing any sound",
            "Try again with another seed, or a shorter song."
        ),
    ]

    public static func describe(_ raw: String) -> TakeError {
        for rule in rules where rule.needles.contains(where: raw.localizedCaseInsensitiveContains) {
            return TakeError(kind: rule.kind, title: rule.title, advice: rule.advice, raw: raw)
        }
        return TakeError(
            kind: .unknown, title: "The generation did not finish",
            advice: "Try again, and read what the engine said below if it happens twice.", raw: raw)
    }
}
