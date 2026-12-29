import CaptionRender
import Foundation

/// Native Swift encoder used by the unattended pipeline instead of the old Python/FFmpeg
/// fallback. It streams through CaptionExport's AVAssetWriter/VideoToolbox pipeline, scales
/// frames with Metal Lanczos (vImage SIMD fallback), and writes H.264 High + AAC 256k.
@main
struct VideoEncodeMain {
  static func main() async {
    do {
      var positional: [URL] = []
      var maxShortEdge: Int?
      var codec = CaptionVideoCodec.h264
      var arguments = Array(CommandLine.arguments.dropFirst())
      while !arguments.isEmpty {
        let argument = arguments.removeFirst()
        switch argument {
        case "--720p":
          maxShortEdge = 720
        case "--max-short-edge":
          guard !arguments.isEmpty, let value = Int(arguments.removeFirst()), value > 0 else {
            throw CaptionRenderError.invalid("--max-short-edge needs a positive integer")
          }
          maxShortEdge = value
        case "--codec":
          guard !arguments.isEmpty, let value = CaptionVideoCodec(rawValue: arguments.removeFirst())
          else {
            throw CaptionRenderError.invalid("--codec needs h264 or hevc")
          }
          codec = value
        case let path where !path.hasPrefix("--"):
          positional.append(URL(fileURLWithPath: path))
        default:
          throw CaptionRenderError.invalid("Unknown argument: \(argument)")
        }
      }
      guard positional.count == 2 else {
        throw CaptionRenderError.invalid("usage: video-encode INPUT OUTPUT [--720p] [--max-short-edge N] [--codec h264|hevc]")
      }
      let report = try await CaptionExport.export(
        movie: positional[0], plan: nil, ranges: nil, output: positional[1],
        codec: codec, maxShortEdge: maxShortEdge)
      print(report.output)
    } catch {
      FileHandle.standardError.write(Data("\(error)\n".utf8))
      exit(1)
    }
  }
}
