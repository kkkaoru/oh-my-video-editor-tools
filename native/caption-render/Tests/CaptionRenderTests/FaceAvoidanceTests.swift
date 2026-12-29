import Foundation
import Testing

@testable import CaptionRender

struct FaceAvoidanceTests {
    static let planJSON = """
      {"version": 1, "clock": "delivery", "movie": "a.mp4", "burned": false,
       "width": 1080, "height": 1920, "rate": 30, "frames": 30,
       "safeLeft": 54, "safeRight": 54, "safeTop": 192, "safeBottom": 192,
       "style": {"fontName": "HiraginoSans-W6", "fontSize": 82.95580110497238,
                 "faceGrow": 0.3, "keyline": 1.443, "whiteBorder": 10.08, "rim": 13,
                 "shadowOpacity": 0.7, "shadowOffsetY": 6, "shadowSigma": 2,
                 "gradientTop": "#97D8F7", "gradientBottom": "#2FB0EE",
                 "topLocation": 0.27, "bottomLocation": 0.39, "outputGamma": 1.961},
       "titles": [{"text": "あいうえお\\nかきくけこ", "startFrame": 0, "endFrame": 30,
                   "x": 0, "y": 100, "graphemeFrames": [0,1,2,3,4,4,5,6,7,8,9]}],
       "nameplate": null}
      """
    static let facesJSON = """
      {"version": 2, "clock": "delivery", "rate": 30, "width": 1080, "height": 1920,
       "source": {"model": "m", "modelSha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "file": "f", "sha256": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
       "samples": [{"frame": 0, "boxes": [{"x": 251, "y": 806, "w": 374, "h": 308, "score": 0.8}]},
                   {"frame": 30, "boxes": [{"x": 251, "y": 806, "w": 374, "h": 308, "score": 0.8}]}]}
      """

    @Test func aCaptionBlockLiftsAboveTheFaceAndCropZoom() throws {
        let plan = try CaptionPlan.decode(Data(Self.planJSON.utf8))
        let faces = try CaptionFaces.decode(Data(Self.facesJSON.utf8))
        let style = plan.style.scaled(by: 100 / plan.style.fontSize)
        let normal = try #require(
            CaptionOverlay.avoidingFaces(
                plan.titles, plan: plan, style: style, faces: faces, verticalCropZoom: 1).first)
        let cropped = try #require(
            CaptionOverlay.avoidingFaces(
                plan.titles, plan: plan, style: style, faces: faces, verticalCropZoom: 1.5).first)
        func bottom(_ title: MotionCaptionTitle) -> Double {
            let size = (title.style ?? style).fontSize
            let lines = Double(title.text.count { $0 == "\n" } + 1)
            let top = 960 - title.y - 24 - 1.16 * size
            return top + (150 / 82.95580110497238) * size + (lines - 1) * 1.448 * size
        }
        #expect(bottom(normal) <= 806 - 60 + 0.01)
        #expect(bottom(cropped) <= 960 - 308 * 1.5 / 2 - 60 + 0.01)
        #expect(cropped.y > normal.y)
    }
}
