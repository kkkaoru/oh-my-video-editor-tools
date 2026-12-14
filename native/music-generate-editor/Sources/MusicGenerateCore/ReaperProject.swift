import Foundation

/// Writes the arrangement as a REAPER project, so a mix started here can be finished in a DAW
/// with the lanes, levels, pans and clip positions already in place.
///
/// REAPER's `.rpp` is plain text: every block is `<TOKEN` … `>`, and each item points at a file on
/// disk. Only what REAPER reads without complaint is written, so the project opens clean.
public enum ReaperProject {
    /// `files` maps a clip's `file` to the absolute path REAPER should read.
    public static func text(
        _ arrangement: Arrangement,
        projectName: String,
        tempo: Double,
        files: (String) -> URL
    ) -> String {
        var lines: [String] = []
        lines.append(
            "<REAPER_PROJECT 0.1 \"7.0/MusicGenerateEditor\" \(Int(Date().timeIntervalSince1970))")
        lines.append("  TEMPO \(fmt(tempo)) 4 4")
        lines.append("  SAMPLERATE 48000 0 0")
        lines.append("  RIPPLE 0")
        for (index, lane) in arrangement.lanes.enumerated() {
            lines.append("  <TRACK {\(uuid())}")
            lines.append("    NAME \(lane.name)")
            lines.append("    VOLPAN \(fmt(lane.muted ? 0 : lane.volume)) \(fmt(lane.pan)) -1 -1 1")
            lines.append("    MUTESOLO \(lane.muted ? 1 : 0) \(lane.solo ? 1 : 0) 0")
            for clip in lane.clips {
                let source = files(clip.file)
                let start = clip.start
                let length = clip.length ?? 0
                lines.append("    <ITEM")
                lines.append("      POSITION \(fmt(start))")
                lines.append("      LENGTH \(fmt(max(0.01, length)))")
                lines.append("      SOFFS \(fmt(clip.offset))")
                lines.append("      PLAYRATE \(fmt(clip.rate)) 1 0 -1 0 0.0025")
                lines.append("      VOLPAN \(fmt(clip.gain)) \(fmt(clip.pan)) 1 -1")
                lines.append("      FADEIN 1 \(fmt(clip.fadeIn)) 0 -1 0 0")
                lines.append("      FADEOUT 1 \(fmt(clip.fadeOut)) 0 -1 0 0")
                if clip.reversed { lines.append("      REVERSE 1") }
                lines.append("      <SOURCE WAVE")
                lines.append("        FILE \"\(source.path)\"")
                lines.append("      >")
                lines.append("    >")
            }
            lines.append("  >")
            _ = index
        }
        lines.append(">")
        _ = projectName
        return lines.joined(separator: "\n") + "\n"
    }

    /// REAPER wants a plain decimal point and no exponent, whatever the locale is.
    private static func fmt(_ value: Double) -> String {
        String(format: "%.6f", value)
    }

    private static func uuid() -> String {
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let head = hex.prefix(8)
        let tail = hex.dropFirst(8).prefix(8)
        return "{\(head)-\(tail)}"
    }
}
