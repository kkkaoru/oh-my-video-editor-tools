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

    @Test func briefSingleDetectionsDoNotShakeTheVerticalCrop() throws {
        let right = "{\"x\":640.0,\"y\":1018.0,\"w\":300.0,\"h\":240.0,\"score\":0.8}"
        let left = "{\"x\":440.0,\"y\":1040.0,\"w\":180.0,\"h\":180.0,\"score\":0.8}"
        var samples: [String] = []
        for frame in stride(from: 0, through: 60, by: 2) {
          let onlyLeft = (22...34).contains(frame)
          let boxes = onlyLeft ? left : "\(left),\(right)"
          samples.append("{\"frame\":\(frame),\"boxes\":[\(boxes)]}")
        }
        let data = Data(
          """
          {"version":2,"clock":"delivery","rate":30,"width":1080,"height":1920,
           "source":{"model":"m","modelSha256":"a","file":"f","sha256":"b"},
           "samples":[\(samples.joined(separator: ","))]}
          """.utf8)
        let faces = try CaptionFaces.decode(data)
        let group = ExportGroup(name: "1", cropEnabled: true, cropZoom: 1.0)
        let track = try #require(
          FaceCrop.verticalPlaybackTrack(
            frameCount: 61, frame: (1080, 1920), faces: faces, group: group,
            content: CGRect(x: 0, y: 656, width: 1080, height: 608)))
        let centres = track.map { Double($0.x) + Double($0.width) / 2 }
        #expect(track.allSatisfy { $0.width == 342 && $0.height == 608 })
        #expect(centres.allSatisfy { abs($0 - 790) <= 2 })
        #expect(zip(centres, centres.dropFirst()).allSatisfy { abs($1 - $0) <= 1 })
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





    @Test func hugeSceneFalsePositiveDoesNotStealTheCrop() throws {
        var samples: [String] = []
        samples.append("{\"frame\":0,\"boxes\":[{\"x\":682.0,\"y\":720.0,\"w\":132.0,\"h\":187.0,\"score\":0.7}]}")
        for frame in stride(from: 100, through: 114, by: 2) {
            samples.append("{\"frame\":\(frame),\"boxes\":[{\"x\":118.0,\"y\":826.0,\"w\":627.0,\"h\":437.0,\"score\":0.3}]}")
        }
        for frame in stride(from: 120, through: 160, by: 2) {
            samples.append("{\"frame\":\(frame),\"boxes\":[{\"x\":577.0,\"y\":657.0,\"w\":190.0,\"h\":189.0,\"score\":0.7}]}")
        }
        let data = Data(
            """
            {"version":2,"clock":"delivery","rate":30,"width":1080,"height":1920,
             "source":{"model":"m","modelSha256":"a","file":"f","sha256":"b"},
             "samples":[\(samples.joined(separator: ","))]}
            """.utf8)
        let faces = try CaptionFaces.decode(data)
        let group = ExportGroup(name: "1", cropEnabled: true, cropZoom: 1.0)
        let track = try #require(
            FaceCrop.verticalPlaybackTrack(
                frameCount: 161, frame: (1080, 1920), faces: faces, group: group,
                content: CGRect(x: 0, y: 648, width: 1080, height: 618)))
        let centre = Double(track[160].x) + Double(track[160].width) / 2
        #expect(abs(centre - 672) <= 8)
    }



    @Test func persistentRightShoulderFalsePositiveDoesNotStealTheCrop() throws {
        var samples: [String] = [
            "{\"frame\":0,\"boxes\":[{\"x\":610.0,\"y\":901.0,\"w\":160.0,\"h\":170.0,\"score\":0.6}]}"
        ]
        for frame in stride(from: 100, through: 130, by: 2) {
            samples.append("{\"frame\":\(frame),\"boxes\":[{\"x\":880.0,\"y\":948.0,\"w\":200.0,\"h\":315.0,\"score\":0.4}]}")
        }
        let data = Data(
            """
            {"version":2,"clock":"delivery","rate":30,"width":1080,"height":1920,
             "source":{"model":"m","modelSha256":"a","file":"f","sha256":"b"},
             "samples":[\(samples.joined(separator: ","))]}
            """.utf8)
        let faces = try CaptionFaces.decode(data)
        let group = ExportGroup(name: "1", cropEnabled: true, cropZoom: 1.0)
        let track = try #require(
            FaceCrop.verticalPlaybackTrack(
                frameCount: 131, frame: (1080, 1920), faces: faces, group: group,
                content: CGRect(x: 0, y: 648, width: 1080, height: 618)))
        let centre = Double(track[130].x) + Double(track[130].width) / 2
        #expect(abs(centre - 690) <= 8)
    }

    @Test func shoulderFalseDetectionDoesNotPullTheCropOffCenter() throws {
        let data = Data(
            """
            {"version":2,"clock":"delivery","rate":30,"width":1080,"height":1920,
             "source":{"model":"m","modelSha256":"a","file":"f","sha256":"b"},
             "samples":[
               {"frame":0,"boxes":[{"x":675.0,"y":905.0,"w":359.0,"h":340.0,"score":0.3}]},
               {"frame":42,"boxes":[{"x":824.0,"y":1026.0,"w":251.0,"h":233.0,"score":0.4}]},
               {"frame":88,"boxes":[{"x":919.0,"y":1030.0,"w":159.0,"h":233.0,"score":0.3}]},
               {"frame":90,"boxes":[{"x":915.0,"y":1036.0,"w":163.0,"h":227.0,"score":0.3}]}
             ]}
            """.utf8)
        let faces = try CaptionFaces.decode(data)
        let group = ExportGroup(name: "1", cropEnabled: true, cropZoom: 1.0)
        let track = try #require(
            FaceCrop.verticalPlaybackTrack(
                frameCount: 200, frame: (1080, 1920), faces: faces, group: group,
                content: CGRect(x: 0, y: 648, width: 1080, height: 618)))
        let centre = Double(track[199].x) + Double(track[199].width) / 2
        #expect(abs(centre - 855) <= 10)
    }

    @Test func verticalPlaybackTrackEasesLargeMoves() throws {
        var samples: [String] = [
            "{\"frame\":0,\"boxes\":[{\"x\":250.0,\"y\":950.0,\"w\":100.0,\"h\":100.0,\"score\":0.7}]}"
        ]
        for frame in stride(from: 10, through: 40, by: 2) {
            let x = 250.0 + 10.0 * Double(frame)
            samples.append("{\"frame\":\(frame),\"boxes\":[{\"x\":\(x),\"y\":950.0,\"w\":100.0,\"h\":100.0,\"score\":0.7}]}")
        }
        for frame in stride(from: 42, through: 60, by: 2) {
            samples.append("{\"frame\":\(frame),\"boxes\":[{\"x\":650.0,\"y\":950.0,\"w\":100.0,\"h\":100.0,\"score\":0.7}]}")
        }
        let data = Data(
            """
            {"version":2,"clock":"delivery","rate":30,"width":1080,"height":1920,
             "source":{"model":"m","modelSha256":"a","file":"f","sha256":"b"},
             "samples":[\(samples.joined(separator: ","))]}
            """.utf8)
        let faces = try CaptionFaces.decode(data)
        let group = ExportGroup(name: "1", cropEnabled: true, cropZoom: 1.0)
        let track = try #require(
            FaceCrop.verticalPlaybackTrack(
                frameCount: 180, frame: (1080, 1920), faces: faces, group: group,
                content: CGRect(x: 0, y: 648, width: 1080, height: 618)))
        let centres = track.map { Double($0.x) + Double($0.width) / 2 }
        let deltas = zip(centres, centres.dropFirst()).map { abs($1 - $0) }
        #expect((deltas.max() ?? 0) <= 100)
        #expect((deltas.max() ?? 0) > 0)
        #expect(abs(centres[179] - 700) <= 5)
    }

    @Test func scaleChangeAfterLongGapReacquiresTheFaceAndCentersIt() throws {
        let data = Data(
            """
            {"version":2,"clock":"delivery","rate":30,"width":1080,"height":1920,
             "source":{"model":"m","modelSha256":"a","file":"f","sha256":"b"},
             "samples":[
               {"frame":0,"boxes":[{"x":435.0,"y":975.0,"w":301.0,"h":285.0,"score":0.8}]},
               {"frame":100,"boxes":[{"x":332.0,"y":958.0,"w":178.0,"h":160.0,"score":0.7}]},
               {"frame":102,"boxes":[{"x":430.0,"y":973.0,"w":178.0,"h":160.0,"score":0.7}]},
               {"frame":104,"boxes":[{"x":508.0,"y":988.0,"w":178.0,"h":160.0,"score":0.7}]},
               {"frame":106,"boxes":[{"x":593.0,"y":1068.0,"w":178.0,"h":160.0,"score":0.7}]},
               {"frame":108,"boxes":[{"x":646.0,"y":1018.0,"w":178.0,"h":160.0,"score":0.7}]},
               {"frame":110,"boxes":[{"x":608.0,"y":1026.0,"w":178.0,"h":160.0,"score":0.7}]},
               {"frame":112,"boxes":[{"x":608.0,"y":955.0,"w":178.0,"h":160.0,"score":0.7}]},
               {"frame":114,"boxes":[{"x":615.0,"y":975.0,"w":178.0,"h":160.0,"score":0.7}]},
               {"frame":116,"boxes":[{"x":581.0,"y":900.0,"w":178.0,"h":160.0,"score":0.7}]},
               {"frame":118,"boxes":[{"x":565.0,"y":925.0,"w":178.0,"h":160.0,"score":0.7}]},
               {"frame":130,"boxes":[{"x":565.0,"y":925.0,"w":178.0,"h":160.0,"score":0.7}]},
               {"frame":150,"boxes":[{"x":565.0,"y":925.0,"w":178.0,"h":160.0,"score":0.7}]},
               {"frame":170,"boxes":[{"x":565.0,"y":925.0,"w":178.0,"h":160.0,"score":0.7}]}
             ]}
            """.utf8)
        let faces = try CaptionFaces.decode(data)
        let group = ExportGroup(name: "1", cropEnabled: true, cropZoom: 1.0)
        let track = try #require(
            FaceCrop.verticalPlaybackTrack(
                frameCount: 171, frame: (1080, 1920), faces: faces, group: group,
                content: CGRect(x: 0, y: 648, width: 1080, height: 618)))
        let centre = Double(track[170].x) + Double(track[170].width) / 2
        #expect(abs(centre - 654) <= 8)
    }

    @Test func farSimilarFalsePositiveDoesNotReplaceTheTrackedCharacter() throws {
        let data = Data(
            """
            {"version":2,"clock":"delivery","rate":30,"width":1080,"height":1920,
             "source":{"model":"m","modelSha256":"a","file":"f","sha256":"b"},
             "samples":[
               {"frame":14,"boxes":[{"x":409.0,"y":895.0,"w":144.0,"h":188.0,"score":0.9}]},
               {"frame":230,"boxes":[{"x":996.0,"y":1045.0,"w":84.0,"h":219.0,"score":0.39}]},
               {"frame":232,"boxes":[{"x":981.0,"y":982.0,"w":98.0,"h":282.0,"score":0.27}]},
               {"frame":234,"boxes":[{"x":988.0,"y":1033.0,"w":92.0,"h":230.0,"score":0.34}]},
               {"frame":236,"boxes":[{"x":976.0,"y":1030.0,"w":104.0,"h":234.0,"score":0.39}]},
               {"frame":238,"boxes":[{"x":968.0,"y":1051.0,"w":112.0,"h":213.0,"score":0.47}]},
               {"frame":298,"boxes":[{"x":978.0,"y":995.0,"w":102.0,"h":269.0,"score":0.5}]},
               {"frame":300,"boxes":[{"x":953.0,"y":985.0,"w":127.0,"h":279.0,"score":0.34}]}
             ]}
            """.utf8)
        let faces = try CaptionFaces.decode(data)
        let group = ExportGroup(name: "1", cropEnabled: true, cropZoom: 1.0)
        let track = try #require(
            FaceCrop.verticalPlaybackTrack(
                frameCount: 310, frame: (1080, 1920), faces: faces, group: group,
                content: CGRect(x: 0, y: 648, width: 1080, height: 618)))
        #expect(track[60] == track[14])
        #expect(track[254] == track[14])
    }

    @Test func longDetectionGapHoldsTheCropInsteadOfPanningOverStillFootage() throws {
        let data = Data(
            """
            {"version":2,"clock":"delivery","rate":30,"width":1080,"height":1920,
             "source":{"model":"m","modelSha256":"a","file":"f","sha256":"b"},
             "samples":[
               {"frame":14,"boxes":[{"x":409.0,"y":895.0,"w":144.0,"h":188.0,"score":0.9}]},
               {"frame":230,"boxes":[{"x":996.0,"y":1045.0,"w":84.0,"h":219.0,"score":0.9}]}
             ]}
            """.utf8)
        let faces = try CaptionFaces.decode(data)
        let group = ExportGroup(name: "1", cropEnabled: true, cropZoom: 1.0)
        let track = try #require(
            FaceCrop.verticalPlaybackTrack(
                frameCount: 100, frame: (1080, 1920), faces: faces, group: group,
                content: CGRect(x: 0, y: 656, width: 1080, height: 608)))
        #expect(track.count == 100)
        #expect(track.allSatisfy { $0 == track[0] })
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
               {"frame":1,"boxes":[{"x":300.0,"y":250.0,"w":100.0,"h":100.0,"score":0.9}]},
               {"frame":2,"boxes":[{"x":350.0,"y":250.0,"w":100.0,"h":100.0,"score":0.9}]},
               {"frame":3,"boxes":[{"x":400.0,"y":250.0,"w":100.0,"h":100.0,"score":0.9}]},
               {"frame":4,"boxes":[{"x":450.0,"y":250.0,"w":100.0,"h":100.0,"score":0.9}]},
               {"frame":5,"boxes":[{"x":500.0,"y":250.0,"w":100.0,"h":100.0,"score":0.9}]},
               {"frame":6,"boxes":[{"x":550.0,"y":250.0,"w":100.0,"h":100.0,"score":0.9}]},
               {"frame":7,"boxes":[{"x":600.0,"y":250.0,"w":100.0,"h":100.0,"score":0.9}]},
               {"frame":8,"boxes":[{"x":650.0,"y":250.0,"w":100.0,"h":100.0,"score":0.9}]},
               {"frame":9,"boxes":[{"x":700.0,"y":250.0,"w":100.0,"h":100.0,"score":0.9}]},
               {"frame":10,"boxes":[{"x":750.0,"y":250.0,"w":100.0,"h":100.0,"score":0.9}]}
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
