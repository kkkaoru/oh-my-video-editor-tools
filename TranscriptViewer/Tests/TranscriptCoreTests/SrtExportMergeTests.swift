import Foundation
import Testing

@testable import TranscriptCore
@testable import TranscriptViewer

/// The `.srt` a group export writes must be the movie's own transcript with only the corrected
/// captions merged in, so the check compares the written text against the source cues.
@MainActor
struct SrtExportMergeTests {
    private func cue(_ start: Double, _ end: Double, _ text: String) -> TranscriptCue {
        TranscriptCue(
            id: Int(start), startSeconds: start, endSeconds: end, startLabel: "", endLabel: "",
            text: text)
    }

    /// A group whose ranges hold nothing but drawn captions has no source-only cue to compare,
    /// so the assertion has to hold rather than report the display text as a lost merge
    /// (user, 2026-12-12: replay-7717976416331090694's group did exactly this).
    @Test func aGroupOfOnlyDrawnCaptionsKeepsTheMergeAssertionTrue() {
        let source = [cue(1, 2, "描いた字幕"), cue(2, 3, "もう一つ")]
        #expect(
            SelfCheck.sourceTextKept(
                source, drawn: ["描いた字幕", "もう一つ"], ranges: [(0, 10)], written: "…"))
    }

    /// A cue the plan does not draw word for word has to survive into the written SRT.
    @Test func aSourceOnlyCueHasToAppearInTheWrittenSrt() {
        let source = [cue(1, 2, "描いた字幕"), cue(2, 3, "字幕にない文")]
        #expect(
            SelfCheck.sourceTextKept(
                source, drawn: ["描いた字幕"], ranges: [(0, 10)],
                written: "描いた字幕\n字幕にない文"))
        #expect(
            !SelfCheck.sourceTextKept(
                source, drawn: ["描いた字幕"], ranges: [(0, 10)], written: "描いた字幕"))
    }

    /// Only a cue whose midpoint falls inside the group's ranges is compared.
    @Test func aCueOutsideTheRangesIsNotCompared() {
        let source = [cue(100, 101, "範囲外")]
        #expect(SelfCheck.sourceTextKept(source, drawn: [], ranges: [(0, 10)], written: ""))
    }
}
