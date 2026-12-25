import CaptionRender
import Foundation
import Testing

@testable import TranscriptViewer

/// Face-anchored crop zoom: zoom 1.0 keeps the whole frame, a higher zoom crops a smaller window
/// centred on the face observed at that frame, and export tracks the same windows per frame.
struct FaceCropTests {
    static func facesJSON() -> Data {
        Data(
            """
            {"version":2,"clock":"delivery","rate":30,"width":1080,"height":1920,
             "source":{"model":"m","modelSha256":"a","file":"f","sha256":"b"},
             "samples":[
               {"frame":0,"boxes":[{"x":290.0,"y":220.0,"w":500.0,"h":600.0,"score":0.9}]},
               {"frame":2,"boxes":[{"x":390.0,"y":420.0,"w":500.0,"h":600.0,"score":0.8}]}
             ]}
            """.utf8)
    }

    @Test func zoomOneKeepsTheWholeFrame() throws {
        let faces = try CaptionFaces.decode(Self.facesJSON())
        #expect(
            FaceCrop.window(
                zoom: 1.0, frame: (1080, 1920), faces: faces, frameIndex: 0) == nil)
        #expect(
            FaceCrop.window(
                zoom: 0.5, frame: (1080, 1920), faces: faces, frameIndex: 0) == nil)
    }

    @Test func theWindowIsCentredOnTheFaceAndClampedInsideTheFrame() throws {
        let faces = try CaptionFaces.decode(Self.facesJSON())
        let window = try #require(
            FaceCrop.window(zoom: 2.0, frame: (1080, 1920), faces: faces, frameIndex: 0))
        #expect(window.width == 540)
        #expect(window.height == 960)
        // Face centre (540, 520): the window's centre matches as far as clamping allows.
        #expect(abs(window.x + window.width / 2 - 540) <= 1)
        #expect(abs(window.y + window.height / 2 - 520) <= 1)
        #expect(window.crop.fits(width: 1080, height: 1920))

        // The second sample is held at frame 1 and its face sits lower; the window moves with it.
        let held = try #require(
            FaceCrop.window(zoom: 2.0, frame: (1080, 1920), faces: faces, frameIndex: 1))
        #expect(abs(held.y + held.height / 2 - 520) <= 1)
        let moved = try #require(
            FaceCrop.window(zoom: 2.0, frame: (1080, 1920), faces: faces, frameIndex: 2))
        #expect(abs(moved.y + moved.height / 2 - 720) <= 1)
    }

    @Test func noFaceFallsBackToTheCentre() {
        let window = FaceCrop.window(
            zoom: 2.0, frame: (1080, 1920), faces: nil, frameIndex: 0)
        #expect(window == CropWindow(x: 270, y: 480, width: 540, height: 960))
    }

    @Test func theTrackHasOneRectPerOutputFrameAndReportsProgress() throws {
        let faces = try CaptionFaces.decode(Self.facesJSON())
        let range = ExportRange(start: 0, end: 0.1)
        let group = ExportGroup(
            name: "1", ranges: [range], cropEnabled: true, cropZoom: 2.0)
        var reports: [(Int, Int)] = []
        let track = try #require(
            FaceCrop.track(
                ranges: [range], group: group, frame: (1080, 1920), faces: faces, rate: 30,
                progress: { reports.append(($0, $1)) }))
        #expect(track.count == 3)
        #expect(track.allSatisfy { $0.width == 540 && $0.height == 960 })
        #expect(reports.last?.0 == 3)
        #expect(reports.last?.1 == 3)
    }

    @Test func aSectionOverrideChangesOnlyItsFrames() throws {
        let faces = try CaptionFaces.decode(Self.facesJSON())
        var first = ExportRange(start: 0, end: 0.05)
        first.cropZoom = 1.0
        let second = ExportRange(start: 0.05, end: 0.1)
        let group = ExportGroup(
            name: "1", ranges: [first, second], cropEnabled: true, cropZoom: 2.0)
        let track = try #require(
            FaceCrop.track(
                ranges: [first, second], group: group, frame: (1080, 1920), faces: faces,
                rate: 30))
        #expect(track.count == 3)
        #expect(track[0].width == 1080 && track[0].height == 1920)
        #expect(track[1].width == 1080 && track[1].height == 1920)
        #expect(track[2].width == 540 && track[2].height == 960)
    }

    @Test func sideBySideFacesKeepOneCharacterWhenScoresSwap() throws {
        let data = Data(
            """
            {"version":2,"clock":"delivery","rate":30,"width":1920,"height":1080,
             "source":{"model":"m","modelSha256":"a","file":"f","sha256":"b"},
             "samples":[
               {"frame":0,"boxes":[
                 {"x":250.0,"y":250.0,"w":300.0,"h":300.0,"score":0.9},
                 {"x":1370.0,"y":250.0,"w":300.0,"h":300.0,"score":0.8}]},
               {"frame":10,"boxes":[
                 {"x":250.0,"y":250.0,"w":300.0,"h":300.0,"score":0.7},
                 {"x":1370.0,"y":250.0,"w":300.0,"h":300.0,"score":0.95}]}
             ]}
            """.utf8)
        let faces = try CaptionFaces.decode(data)
        let group = ExportGroup(name: "1", cropEnabled: true, cropZoom: 1.5)
        let track = try #require(
            FaceCrop.verticalPlaybackTrack(
                frameCount: 11, frame: (1920, 1080), faces: faces, group: group,
                content: CGRect(x: 0, y: 0, width: 1920, height: 1080)))
        #expect(track.count == 11)
        #expect(track.allSatisfy { $0.width == 396 && $0.height == 704 })
        #expect(track.allSatisfy { $0.x < 500 })
    }

    @Test func cropSettingsRoundTripThroughTheGroupSidecar() throws {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "facecrop-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = folder.appending(path: "movie.mp4")
        try Data().write(to: movie)
        var range = ExportRange(start: 1, end: 2)
        range.cropZoom = 1.25
        let group = ExportGroup(
            name: "1", ranges: [range], cropEnabled: true, cropZoom: 1.5)
        LoopClipFiles.saveGroups([group], for: movie)
        let loaded = LoopClipFiles.savedGroups(of: movie)
        #expect(loaded.count == 1)
        #expect(loaded[0].cropEnabled)
        #expect(abs(loaded[0].cropZoom - 1.5) < 0.0001)
        #expect(abs((loaded[0].ranges[0].cropZoom ?? 0) - 1.25) < 0.0001)
    }

    /// The face moving between observations must not step the crop window: the track
    /// interpolates the centre and eases it, so adjacent frames move gradually (user, 2026-12-23).
    @Test func theTrackEasesFaceMovementInsteadOfStepping() throws {
        let data = Data(
            """
            {"version":2,"clock":"delivery","rate":30,"width":1080,"height":1920,
             "source":{"model":"m","modelSha256":"a","file":"f","sha256":"b"},
             "samples":[
               {"frame":0,"boxes":[{"x":250.0,"y":250.0,"w":100.0,"h":100.0,"score":0.9}]},
               {"frame":10,"boxes":[{"x":650.0,"y":850.0,"w":100.0,"h":100.0,"score":0.9}]}
             ]}
            """.utf8)
        let faces = try CaptionFaces.decode(data)
        let range = ExportRange(start: 0, end: 0.4)
        let group = ExportGroup(
            name: "1", ranges: [range], cropEnabled: true, cropZoom: 2.0)
        let track = try #require(
            FaceCrop.track(
                ranges: [range], group: group, frame: (1080, 1920), faces: faces, rate: 30))
        #expect(track.count == 12)
        let centres = track.map { Double($0.x) + Double($0.width) / 2 }
        let deltas = zip(centres, centres.dropFirst()).map { abs($1 - $0) }
        // The face moves 60 px per frame in y; the eased track never steps more than that (a
        // held sample would jump 120 px at the next observation).
        #expect(deltas.allSatisfy { $0 <= 65 })
        #expect((deltas.max() ?? 0) > 0)
        // The window still stays inside the frame through the movement.
        #expect(track.allSatisfy { $0.x >= 0 && $0.x + $0.width <= 1080 })
    }

    @Test func playbackTrackUsesTheGroupZoomAndStaysInsideTheFrame() throws {
        let faces = try CaptionFaces.decode(Self.facesJSON())
        let range = ExportRange(start: 0, end: 0.1)
        let group = ExportGroup(
            name: "1", ranges: [range], cropEnabled: true, cropZoom: 1.5)
        let track = try #require(
            FaceCrop.playbackTrack(
                frameCount: 3, frame: (1080, 1920), faces: faces, group: group))
        #expect(track.count == 3)
        #expect(track.allSatisfy { $0.width == 720 && $0.height == 1280 })
        #expect(track.allSatisfy { $0.crop.fits(width: 1080, height: 1920) })
        let disabled = ExportGroup(
            name: "1", ranges: [range], cropEnabled: false, cropZoom: 1.5)
        #expect(
            FaceCrop.playbackTrack(
                frameCount: 3, frame: (1080, 1920), faces: faces, group: disabled) == nil)
    }
}
