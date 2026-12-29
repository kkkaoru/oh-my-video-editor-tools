import Foundation
import Testing

@testable import TranscriptViewer

struct EncodeQualityTests {
    @Test func the720pEncoderUsesTheHighQualitySettings() {
        let high = CropExport.videoArguments(shortEdge: 720)
        #expect(high.contains("slow"))
        #expect(high.contains("14"))
        #expect(high.contains("high"))
        #expect(high.contains("4.1"))
        let full = CropExport.videoArguments(shortEdge: 1080)
        #expect(full.contains("medium"))
        #expect(full.contains("16"))
        let joined = ExportJoin.arguments(
            pieces: [], rendered: [], durations: [], canvas: (720, 1280), rate: 30,
            jingle: nil, output: URL(fileURLWithPath: "/dev/null"))
        #expect(joined.contains("slow"))
        #expect(joined.contains("14"))
        #expect(joined.contains("256k"))
    }
}
