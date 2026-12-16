import AVFoundation
import Foundation

/// A finished audio file: WAV straight from the mix, MP3 and FLAC through the bundled ffmpeg.
public enum ExportFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case wav
    case mp3
    case flac

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .wav: Loc.t("WAV (lossless)")
        case .mp3: Loc.t("MP3 320 kbps")
        case .flac: Loc.t("FLAC (lossless)")
        }
    }

    public var fileExtension: String { rawValue }

    /// What each format is for, said in one line beside it in the download menu.
    public var detail: String {
        switch self {
        case .wav: Loc.t("The untouched mix, for an editor")
        case .mp3: Loc.t("Small, and plays anywhere")
        case .flac: Loc.t("Lossless, and smaller than WAV")
        }
    }

    var ffmpegArguments: [String]? {
        switch self {
        case .wav: nil
        case .mp3: ["-codec:a", "libmp3lame", "-b:a", "320k"]
        case .flac: ["-codec:a", "flac", "-compression_level", "8"]
        }
    }
}

/// Writes a rendered mix to disk, with the tags a player shows.
public enum AudioExport {
    public enum Failure: Error, CustomStringConvertible {
        case ffmpeg(String)
        case cannotWrite(String)

        public var description: String {
            switch self {
            case .ffmpeg(let message): "ffmpeg: \(message)"
            case .cannotWrite(let path): "cannot write \(path)"
            }
        }
    }

    /// Metadata written into the file, so a download is not an untitled blob.
    public struct Tags: Sendable {
        public var title: String
        public var artist: String
        public var album: String
        public var comment: String

        public init(
            title: String, artist: String = "MusicGenerateEditor", album: String = "",
            comment: String = ""
        ) {
            self.title = title
            self.artist = artist
            self.album = album
            self.comment = comment
        }
    }

    /// Locates ffmpeg: the app bundle first, then the usual Homebrew places, then PATH.
    public static func ffmpeg() -> URL? {
        locateFFmpeg(
            bundled: Bundle.main.url(forAuxiliaryExecutable: "ffmpeg"),
            path: ProcessInfo.processInfo.environment["PATH"] ?? "")
    }

    static func locateFFmpeg(
        bundled: URL?,
        path: String,
        standard: [URL] = [
            URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg"),
            URL(fileURLWithPath: "/usr/local/bin/ffmpeg"),
        ]
    ) -> URL? {
        var candidates: [URL] = []
        if let bundled { candidates.append(bundled) }
        candidates += standard
        for candidate in candidates
        where FileManager.default.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
        for folder in path.split(separator: ":") {
            let url = URL(fileURLWithPath: String(folder)).appending(path: "ffmpeg")
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }

    /// Writes `buffer` as `format`, attaching `tags` and, when given, the cover picture.
    public static func write(
        _ buffer: AVAudioPCMBuffer,
        to destination: URL,
        format: ExportFormat,
        tags: Tags,
        cover: URL? = nil
    ) throws {
        guard let arguments = format.ffmpegArguments else {
            try AudioAssembly.write(buffer, to: destination)
            return
        }
        guard let ffmpeg = ffmpeg() else { throw Failure.ffmpeg("not installed") }
        let temporary = destination.deletingLastPathComponent()
            .appending(path: ".mix-\(UUID().uuidString).wav")
        try AudioAssembly.write(buffer, to: temporary)
        defer { try? FileManager.default.removeItem(at: temporary) }

        var command = [ffmpeg.path, "-y", "-i", temporary.path]
        if let cover { command += ["-i", cover.path] }
        command += ["-map", "0:a"]
        if cover != nil {
            command += ["-map", "1:v", "-disposition:v", "attached_pic"]
        }
        command += arguments
        command += ["-metadata", "title=\(tags.title)"]
        command += ["-metadata", "artist=\(tags.artist)"]
        if !tags.album.isEmpty { command += ["-metadata", "album=\(tags.album)"] }
        if !tags.comment.isEmpty { command += ["-metadata", "comment=\(tags.comment)"] }
        command += [destination.path]

        let process = Process()
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst())
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
            FileManager.default.fileExists(atPath: destination.path)
        else {
            throw Failure.ffmpeg(
                String(decoding: output.suffix(600), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}
