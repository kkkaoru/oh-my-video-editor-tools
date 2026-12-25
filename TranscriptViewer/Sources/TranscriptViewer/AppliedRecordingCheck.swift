import Foundation

/// `--self-check-applied RECORDING`: mechanically verifies through TranscriptViewer's own library
/// scan that `RECORDING` is applied as an edited delivery: exactly one edited video is listed,
/// its original-only entry is gone, its movie and transcript exist, and its cues are loaded
/// (user, 2026-12-24). Prints PASS/FAIL for each condition and exits non-zero on failure.
@MainActor
enum AppliedRecordingCheck {
    static func recording(_ arguments: [String]) -> String? {
        guard let flag = arguments.firstIndex(of: "--self-check-applied") else { return nil }
        let value = arguments.indices.contains(flag + 1) ? arguments[flag + 1] : ""
        return value.isEmpty ? nil : value
    }

    static func run(recording: String, session: PlaybackSession) async -> Int32 {
        setvbuf(stdout, nil, _IOLBF, 0)
        var failures = 0
        func report(_ name: String, _ ok: Bool, _ detail: String) {
            print("self-check-applied \(name) \(ok ? "PASS" : "FAIL") \(detail)")
            if !ok { failures += 1 }
        }
        session.loadDefaultLibrary()
        let settled = await wait(120) { !session.isScanning }
        report(
            "scan", settled,
            "library=\(session.libraryPath) videos=\(session.videos.count)"
                + " scanning=\(session.isScanning)")
        let wanted =
            recording.hasPrefix("replay-") || recording.hasPrefix("youtube-")
            ? recording : "replay-\(recording)"
        let matches = session.videos.filter { $0.recordingID == wanted }
        let edited = matches.filter { !$0.isOriginalOnly }
        let originals = matches.filter { $0.isOriginalOnly }
        report(
            "listed", edited.count == 1 && originals.isEmpty,
            "recording=\(wanted) edited=\(edited.count) originalOnly=\(originals.count)")
        guard let video = edited.first else {
            print("self-check-applied FAIL failures=\(failures + 1)")
            return 1
        }
        let movieExists = FileManager.default.fileExists(atPath: video.movieURL.path)
        report("movie", movieExists, "path=\(video.movieURL.path)")
        let transcriptExists = FileManager.default.fileExists(
            atPath: video.transcriptURL.path)
        report(
            "transcript", video.hasTranscript && transcriptExists,
            "hasTranscript=\(video.hasTranscript) cues=\(video.cues.count)"
                + " path=\(video.transcriptURL.path)")
        report(
            "cues", !video.cues.isEmpty,
            "count=\(video.cues.count) title=\(video.title)")
        print("self-check-applied \(failures == 0 ? "PASS" : "FAIL") failures=\(failures)")
        return failures == 0 ? 0 : 1
    }

    private static func wait(
        _ seconds: Double, _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }
}
