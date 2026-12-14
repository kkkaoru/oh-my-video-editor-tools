import Foundation

/// Writes the arrangement as a DAWproject file: the open exchange format Bitwig, Studio One and
/// Cubase read. It is a zip holding one `project.xml`; times are in quarter notes, so the song
/// keeps its tempo and bar positions in the receiving DAW.
public enum DawProject {
    public enum Failure: Error, CustomStringConvertible {
        case zip(String)

        public var description: String {
            switch self {
            case .zip(let message): "cannot pack the project: \(message)"
            }
        }
    }

    /// The XML for one arrangement. `files` maps a clip's `file` to the absolute path to read.
    public static func xml(
        _ arrangement: Arrangement,
        title: String,
        tempo: Double,
        files: (String) -> URL
    ) -> String {
        let beatsPerSecond = tempo / 60
        var lines: [String] = []
        lines.append("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>")
        lines.append("<Project version=\"1.0\">")
        lines.append("  <Application name=\"MusicGenerateEditor\" version=\"1.0\"/>")
        lines.append("  <Transport>")
        lines.append(
            "    <Tempo max=\"960.000000\" min=\"20.000000\" value=\"\(fmt(tempo))\" unit=\"bpm\" id=\"\(id())\"/>"
        )
        lines.append("    <TimeSignature numerator=\"4\" denominator=\"4\" id=\"\(id())\"/>")
        lines.append("  </Transport>")
        lines.append("  <Structure>")
        var trackIDs: [(Lane, String)] = []
        for lane in arrangement.lanes {
            let track = id()
            trackIDs.append((lane, track))
            lines.append(
                "    <Track contentType=\"audio\" loaded=\"true\" id=\"\(track)\" name=\"\(escape(lane.name))\" color=\"\(argb(lane.hue))\">"
            )
            lines.append(
                "      <Channel role=\"regular\" volume=\"\(fmt(lane.muted ? 0 : lane.volume))\" pan=\"\(fmt(lane.pan))\" id=\"\(id())\">"
            )
            lines.append("        <Mute value=\"\(lane.muted)\" id=\"\(id())\"/>")
            lines.append("        <Solo value=\"\(lane.solo)\" id=\"\(id())\"/>")
            lines.append("      </Channel>")
            lines.append("    </Track>")
        }
        lines.append("  </Structure>")
        lines.append("  <Arrangement id=\"\(id())\">")
        lines.append("    <Lanes timeUnit=\"beats\" id=\"\(id())\">")
        for (lane, track) in trackIDs {
            lines.append("      <Lanes track=\"\(track)\" id=\"\(id())\">")
            lines.append("        <Clips id=\"\(id())\">")
            for clip in lane.clips {
                let start = clip.start * beatsPerSecond
                let length = max(0.01, (clip.length ?? 0) * beatsPerSecond)
                let offset = clip.offset * beatsPerSecond
                lines.append(
                    "          <Clip time=\"\(fmt(start))\" duration=\"\(fmt(length))\" playStart=\"\(fmt(offset))\" contentTimeUnit=\"beats\" fadeTimeUnit=\"beats\" id=\"\(id())\">"
                )
                lines.append(
                    "            <Audio algorithm=\"deflate\" channels=\"2\" destinationChannel=\"\(id())\">"
                )
                lines.append(
                    "              <File path=\"\(escape(files(clip.file).path))\"/>")
                lines.append("            </Audio>")
                lines.append("            <Gain value=\"\(fmt(clip.gain))\" id=\"\(id())\"/>")
                lines.append("          </Clip>")
            }
            lines.append("        </Clips>")
            lines.append("      </Lanes>")
        }
        lines.append("    </Lanes>")
        lines.append("  </Arrangement>")
        lines.append("</Project>")
        _ = title
        return lines.joined(separator: "\n") + "\n"
    }

    /// Writes `project.xml` into `directory` and packs it into `url` with `ditto`, which is part
    /// of macOS. The staging folder lives inside the project bundle and is removed afterwards.
    public static func write(
        _ arrangement: Arrangement,
        title: String,
        tempo: Double,
        files: (String) -> URL,
        staging: URL,
        to url: URL
    ) throws {
        let manager = FileManager.default
        try? manager.removeItem(at: staging)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        let xmlURL = staging.appending(path: "project.xml")
        try xml(arrangement, title: title, tempo: tempo, files: files)
            .write(to: xmlURL, atomically: true, encoding: .utf8)
        try? manager.removeItem(at: url)

        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        zip.arguments = ["-c", "-k", "--norsrc", staging.path, url.path]
        let pipe = Pipe()
        zip.standardError = pipe
        try zip.run()
        zip.waitUntilExit()
        try? manager.removeItem(at: staging)
        guard zip.terminationStatus == 0 else {
            let message =
                String(
                    data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw Failure.zip(message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private static func fmt(_ value: Double) -> String { String(format: "%.6f", value) }

    private static func id() -> String { UUID().uuidString }

    /// DAWproject colours are ARGB hex; the lane's hue becomes a saturated colour.
    private static func argb(_ hue: Double) -> String {
        let h = hue.truncatingRemainder(dividingBy: 1)
        let i = Int(h * 6)
        let f = h * 6 - Double(i)
        let v = 0.85
        let s = 0.55
        let p = v * (1 - s)
        let q = v * (1 - f * s)
        let t = v * (1 - (1 - f) * s)
        let rgb: (Double, Double, Double)
        switch i % 6 {
        case 0: rgb = (v, t, p)
        case 1: rgb = (q, v, p)
        case 2: rgb = (p, v, t)
        case 3: rgb = (p, q, v)
        case 4: rgb = (t, p, v)
        default: rgb = (v, p, q)
        }
        return String(
            format: "FF%02X%02X%02X", Int(rgb.0 * 255), Int(rgb.1 * 255), Int(rgb.2 * 255))
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
