import CaptionRender
import Foundation
import Testing

@testable import TranscriptViewer

@MainActor
struct PortraitCropTests {
    @Test func liveWindowOverridesTheCompositorTrack() {
        let state = CropPlaybackState()
        let frame = (width: 1080, height: 1920)
        let window = FaceCrop.window(zoom: 1.5, center: (540, 960), frame: frame)
        #expect(window != nil)
        state.setLive(window)
        #expect(state.window(at: 0) == window)
        state.setLive(nil)
        #expect(state.window(at: 0) == nil)
    }

    @Test func landscapeVerticalWindowIsNineBySixteenInsideTheVideo() {
        let window = FaceCrop.verticalWindow(
            zoom: 1.0, center: (960, 540), frame: (width: 1920, height: 1080))
        #expect(window != nil)
        if let window {
            #expect(window.height == 1056)
            #expect(window.width == 594)
            #expect(window.x == 663)
            #expect(window.y == 12)
        }
        let zoomed = FaceCrop.verticalWindow(
            zoom: 2.0, center: (960, 540), frame: (width: 1920, height: 1080))
        #expect(zoomed?.width == 306)
        #expect(zoomed?.height == 544)
    }

    @Test func portraitVerticalWindowStaysNineBySixteen() {
        let window = FaceCrop.verticalWindow(
            zoom: 1.0, center: (540, 960), frame: (width: 1080, height: 1920))
        #expect(window?.width == 1080)
        #expect(window?.height == 1920)
        let zoomed = FaceCrop.verticalWindow(
            zoom: 2.0, center: (540, 960), frame: (width: 1080, height: 1920))
        #expect(zoomed?.width == 540)
        #expect(zoomed?.height == 960)
    }

    @Test func portraitVerticalWindowPansToEdgeWithoutBackground() {
        for centerX in [382.0, 291.0] {
            let window = FaceCrop.verticalWindow(
                zoom: 1.3, center: (centerX, 960), frame: (width: 1080, height: 1920))
            #expect(window?.width == 828)
            #expect(window?.height == 1472)
            #expect(window?.x == 0)
        }
    }

    @Test func portraitVerticalTrackDoesNotOscillateZoomAtEdge() throws {
        let data = Data(
            """
            {"version":2,"clock":"delivery","rate":30,"width":1080,"height":1920,
             "source":{"model":"m","modelSha256":"a","file":"f","sha256":"b"},
             "samples":[
               {"frame":0,"boxes":[{"x":300.0,"y":900.0,"w":360.0,"h":360.0,"score":0.9}]},
               {"frame":10,"boxes":[{"x":20.0,"y":900.0,"w":360.0,"h":360.0,"score":0.9}]},
               {"frame":20,"boxes":[{"x":300.0,"y":900.0,"w":360.0,"h":360.0,"score":0.9}]}
             ]}
            """.utf8)
        let faces = try CaptionFaces.decode(data)
        let group = ExportGroup(name: "1", cropEnabled: true, cropZoom: 1.3)
        let track = try #require(
            FaceCrop.verticalPlaybackTrack(
                frameCount: 21, frame: (1080, 1920), faces: faces, group: group))
        #expect(Set(track.map(\.width)).count == 1)
        #expect(track.allSatisfy { $0.width == 828 })
    }

    @Test func liveCropWindowMovesSmoothlyBetweenRecognitionSamples() {
        let state = CropPlaybackState()
        let start = CropWindow(x: 0, y: 0, width: 608, height: 1080)
        let target = CropWindow(x: 200, y: 0, width: 608, height: 1080)
        state.setLive(start)
        state.setLive(target, at: 1.0, duration: 0.5)
        #expect(state.window(at: 1.0)?.x == 0)
        #expect(state.window(at: 1.25)?.x == 100)
        #expect(state.window(at: 1.5)?.x == 200)
    }

    @Test func landscapeVerticalWindowExcludesLetterboxBarsAndIsNineBySixteen() {
        let content = CGRect(x: 0, y: 656, width: 1080, height: 608)
        let window = FaceCrop.verticalWindow(
            zoom: 1.0, center: (540, 960), frame: (width: 1080, height: 1920),
            content: content)
        #expect(window?.width == 342)
        #expect(window?.height == 608)
        #expect(window?.x == 369)
        #expect(window?.y == 656)
    }

    @Test func landscapeVerticalZoomMovesTheTopAndBottomInsideTheContent() {
        let content = CGRect(x: 0, y: 656, width: 1080, height: 608)
        let base = FaceCrop.verticalWindow(
            zoom: 1.0, center: (540, 960), frame: (width: 1080, height: 1920),
            content: content)
        let zoomed = FaceCrop.verticalWindow(
            zoom: 1.5, center: (540, 960), frame: (width: 1080, height: 1920),
            content: content)
        #expect(base?.width == 342 && base?.height == 608)
        #expect(zoomed?.width == 234 && zoomed?.height == 416)
        if let zoomed {
            #expect(Double(zoomed.y) > content.minY)
            #expect(Double(zoomed.y + zoomed.height) < content.maxY)
        }
    }


    @Test func verticalPlaybackTrackMovesWithTheCharacter() throws {
        let data = Data(
            """
            {"version":2,"clock":"delivery","rate":30,"width":1080,"height":1920,
             "source":{"model":"m","modelSha256":"a","file":"f","sha256":"b"},
             "samples":[
               {"frame":0,"boxes":[{"x":260.0,"y":1000.0,"w":180.0,"h":180.0,"score":0.9}]},
               {"frame":10,"boxes":[{"x":700.0,"y":1000.0,"w":180.0,"h":180.0,"score":0.9}]}
             ]}
            """.utf8)
        let faces = try CaptionFaces.decode(data)
        let group = ExportGroup(name: "1", cropEnabled: true, cropZoom: 1.0)
        let content = CGRect(x: 0, y: 656, width: 1080, height: 608)
        let track = try #require(
            FaceCrop.verticalPlaybackTrack(
                frameCount: 11, frame: (1080, 1920), faces: faces, group: group,
                content: content))
        #expect(track.count == 11)
        #expect(track.allSatisfy { $0.width == 342 && $0.height == 608 })
        #expect(track[0].x < track[10].x)
        let state = CropPlaybackState()
        state.update(track: track, rate: 30)
        #expect(state.window(at: 0) == track[0])
        #expect(state.window(at: 10.0 / 30.0) == track[10])
    }

    @Test func cropScaleKeeps108AndUsesRange() {
        let model = ExportModel()
        model.verticalCropEnabled = true
        model.setGroupCropZoom(1.08)
        #expect(abs(model.groups[0].cropZoom - 1.08) < 0.0001)
        model.setGroupCropZoom(0.05)
        #expect(model.groups[0].cropZoom == 0.1)
        model.setGroupCropZoom(3.0)
        #expect(model.groups[0].cropZoom == 2.0)
        let base = FaceCrop.verticalWindow(
            zoom: 1.0, center: (960, 540), frame: (width: 1920, height: 1080))
        let zoomed = FaceCrop.verticalWindow(
            zoom: 1.08, center: (960, 540), frame: (width: 1920, height: 1080))
        #expect(base != zoomed)
        #expect(CropWindow.zoomRange == 0.1...2.0)
        #expect(CropWindow.defaultZoom == 1.0)
    }

    @Test func exportCropMasterSwitchEnablesTheGroup() {
        let model = ExportModel()
        let group = ExportGroup(name: "1", cropEnabled: false, cropZoom: 1.0)
        #expect(model.effectiveCropGroup(group, active: false) == nil)
        let active = model.effectiveCropGroup(group, active: true)
        #expect(active?.cropEnabled == true)
        #expect(active?.cropZoom == 1.2)
        model.liveCropEnabled = true
        model.exportCropEnabled = true
        #expect(model.liveCropEnabled && model.exportCropEnabled)
    }
}
