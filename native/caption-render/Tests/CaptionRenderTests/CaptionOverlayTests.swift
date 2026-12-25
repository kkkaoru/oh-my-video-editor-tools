import CoreGraphics
import Foundation
import Testing

@testable import CaptionRender

struct CaptionOverlayTests {
  static let style = MotionCaptionRendererTests.style
  static let first = MotionCaptionTitle(
    text: "口I", startFrame: 0, endFrame: 4, x: 0, y: 0, graphemeFrames: [0, 2])
  static let second = MotionCaptionTitle(
    text: "日", startFrame: 2, endFrame: 6, x: 0, y: -60, graphemeFrames: [2])

  static func overlay(fill: CaptionFill? = nil, shadow: CaptionShadow? = nil) throws
    -> CaptionOverlay
  {
    try CaptionOverlay(
      titles: [first, second], style: style, fill: fill, shadow: shadow, canvasWidth: 320,
      canvasHeight: 320)
  }

  @Test func aPresetFaceOfAnotherSizeRebreaksTheLineAndKeepsEveryOnset() throws {
    // A subtitle preset states a face size of its own, so the breaks the plan measured at its
    // own size no longer fit. The plan here fits "あいう" in one 320 px line at 60 pt.
    let json = """
      {"version": 1, "clock": "delivery", "movie": "a.mp4", "burned": false,
       "width": 320, "height": 240, "rate": 30, "frames": 30, "style": \(CaptionPlanTests.style),
       "titles": [{"text": "あいう", "startFrame": 0, "endFrame": 30, "x": 0, "y": 0,
                   "graphemeFrames": [0, 5, 10]}], "nameplate": null}
      """
    let plan = try CaptionPlan.decode(Data(json.utf8))
    let drawn = try #require(CaptionOverlay(plan: plan).titles.first)
    #expect(drawn.text == "あいう")
    // Twice the face no longer fits the line, so it is broken again — every character kept,
    // each still carrying the onset the ASR gave it.
    let larger = try #require(CaptionOverlay(plan: plan, style: plan.style.scaled(by: 2)).titles.first)
    #expect(larger.text.contains("\n"))
    #expect(larger.text.filter { $0 != "\n" } == "あいう")
    // One onset per character, the break included, and each character keeps its own frame.
    #expect(larger.graphemeFrames.count == larger.text.count)
    #expect(
      zip(larger.text, larger.graphemeFrames).filter { $0.0 != "\n" }.map(\.1) == [0, 5, 10])
  }

  @Test func aPresetFaceOfThePlansOwnSizeKeepsThePlansBreaks() throws {
    let json = """
      {"version": 1, "clock": "delivery", "movie": "a.mp4", "burned": false,
       "width": 320, "height": 240, "rate": 30, "frames": 30, "style": \(CaptionPlanTests.style),
       "titles": [{"text": "あいう", "startFrame": 0, "endFrame": 30, "x": 0, "y": 0,
                   "graphemeFrames": [0, 5, 10]}], "nameplate": null}
      """
    let plan = try CaptionPlan.decode(Data(json.utf8))
    let same = try #require(CaptionOverlay(plan: plan, style: plan.style).titles.first)
    #expect(same == plan.titles.first)
  }

  @Test func aPresetFaceKeepsAPlannedLineThatStillFits() throws {
    // 12:03.431 of youtube-Admr9GwV4ks: the plan breaks "ポストカードね" / "もともとは" on a
    // 1080x1920 canvas with 54 px side margins. Style 20's preset face is 88 pt against the
    // plan's 82.96, so the re-break ran even though both planned lines fit the safe width
    // (user, 2026-12-14: "`ね` is displayed in a line that is automatically inserted").
    let json = """
      {"version": 1, "clock": "delivery", "movie": "a.mp4", "burned": false,
       "width": 1080, "height": 1920, "rate": 30, "frames": 30,
       "safeLeft": 54, "safeRight": 54, "safeTop": 192, "safeBottom": 192,
       "style": {"fontName": "HiraginoSans-W6", "fontSize": 82.95580110497238,
                 "faceGrow": 0.3, "keyline": 1.443, "whiteBorder": 10.08, "rim": 13,
                 "shadowOpacity": 0.7, "shadowOffsetY": 6, "shadowSigma": 2,
                 "gradientTop": "#97D8F7", "gradientBottom": "#2FB0EE",
                 "topLocation": 0.27, "bottomLocation": 0.39, "outputGamma": 1.961},
       "titles": [{"text": "ポストカードね\\nもともとは", "startFrame": 0, "endFrame": 30,
                   "x": 0, "y": 0,
                   "graphemeFrames": [0, 1, 2, 3, 4, 5, 6, 6, 7, 8, 9, 10, 11]}],
       "nameplate": null}
      """
    let plan = try CaptionPlan.decode(Data(json.utf8))
    let preset = plan.style.scaled(by: 88 / plan.style.fontSize)
    let drawn = try #require(CaptionOverlay(plan: plan, style: preset).titles.first)
    #expect(drawn.text == "ポストカードね\nもともとは")
  }

  @Test func anIndicatedBreakInsideTheSafeZoneIsKept() throws {
    // 36:41.055 of youtube-Admr9GwV4ks: the plan puts "め切り時間は14時、" / "抽選発表". Both
    // lines fit the 972 px safe width even at the preset's 88 pt face (880 and 352 px), so the
    // indicated break is inside the safe zone and must be drawn as indicated (user, 2026-12-14).
    let json = """
      {"version": 1, "clock": "delivery", "movie": "a.mp4", "burned": false,
       "width": 1080, "height": 1920, "rate": 30, "frames": 30,
       "safeLeft": 54, "safeRight": 54, "safeTop": 192, "safeBottom": 192,
       "style": {"fontName": "HiraginoSans-W6", "fontSize": 82.95580110497238,
                 "faceGrow": 0.3, "keyline": 1.443, "whiteBorder": 10.08, "rim": 13,
                 "shadowOpacity": 0.7, "shadowOffsetY": 6, "shadowSigma": 2,
                 "gradientTop": "#97D8F7", "gradientBottom": "#2FB0EE",
                 "topLocation": 0.27, "bottomLocation": 0.39, "outputGamma": 1.961},
       "titles": [{"text": "め切り時間は14時、\\n抽選発表", "startFrame": 0, "endFrame": 30,
                   "x": 0, "y": 0,
                   "graphemeFrames": [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 9, 10, 11, 12, 13]}],
       "nameplate": null}
      """
    let plan = try CaptionPlan.decode(Data(json.utf8))
    let preset = plan.style.scaled(by: 88 / plan.style.fontSize)
    let drawn = try #require(CaptionOverlay(plan: plan, style: preset).titles.first)
    #expect(drawn.text == "め切り時間は14時、\n抽選発表")
  }

  @Test func aShrunkTitleKeepsTheChosenStylesLook() throws {
    // 1:10:00.247 of youtube-75QiZUchPrs: the placement shrinks a tall title to fit above the
    // face and stores the plan's style at that smaller face on the title. Drawn in a chosen
    // preset it must keep the preset's colours and only take the smaller face (user, 2026-12-20).
    let json = """
      {"version": 1, "clock": "delivery", "movie": "a.mp4", "burned": false,
       "width": 320, "height": 240, "rate": 30, "frames": 30, "style": \(CaptionPlanTests.style),
       "titles": [{"text": "配信しか\\n見れてなかったけど", "startFrame": 0, "endFrame": 30,
                   "x": 0, "y": 0,
                   "graphemeFrames": [0, 1, 2, 3, 4, 5, 5, 6, 7, 8, 9, 10, 11, 12],
                   "style": {"fontName": "HiraginoSans-W6", "fontSize": 48, "faceGrow": 0.3,
                             "keyline": 1.4, "whiteBorder": 6, "rim": 8,
                             "shadowOpacity": 0.7, "shadowOffsetY": 6, "shadowSigma": 2,
                             "gradientTop": "#97D8F7", "gradientBottom": "#2FB0EE",
                             "topLocation": 0.27, "bottomLocation": 0.39, "outputGamma": 1.961}}],
       "nameplate": null}
      """
    let plan = try CaptionPlan.decode(Data(json.utf8))
    let preset = try plan.style.applying(
      CaptionFill(top: "#FFD8F7", bottom: "#9099F3", gradient: true))
    let drawn = try #require(CaptionOverlay(plan: plan, style: preset).titles.first)
    #expect(drawn.style?.gradientTop == "#FFD8F7")
    #expect(drawn.style?.gradientBottom == "#9099F3")
    #expect(drawn.style?.fontSize == 48)
    #expect(drawn.text == "配信しか\n見れてなかったけど")
  }

  @Test func singleFillUsesTheTopColour() throws {
    let single = try Self.style.applying(
      CaptionFill(top: "#FF0000", bottom: "#0000FF", gradient: false))
    let both = try Self.style.applying(
      CaptionFill(top: "#FF0000", bottom: "#0000FF", gradient: true))
    #expect((single.gradientTop, single.gradientBottom) == ("#FF0000", "#FF0000"))
    #expect((both.gradientTop, both.gradientBottom) == ("#FF0000", "#0000FF"))
    #expect(single.fontSize == Self.style.fontSize)
    #expect(throws: CaptionRenderError.invalid("Invalid Motion caption style: a colour is not #RRGGBB")) {
      try Self.style.applying(CaptionFill(top: "red", bottom: "#0000FF", gradient: false))
    }
  }

  @Test func aFillCanRecolourTheBorderBand() throws {
    let green = try Self.style.applying(
      CaptionFill(top: "#FFFFFF", bottom: "#FFFFFF", gradient: false, border: "#2DB84B"))
    let kept = try Self.style.applying(
      CaptionFill(top: "#FFFFFF", bottom: "#FFFFFF", gradient: false))
    #expect(green.whiteBorderColor == "#2DB84B")
    #expect(kept.whiteBorderColor == nil)
    #expect(throws: CaptionRenderError.invalid("Invalid Motion caption style: a colour is not #RRGGBB")) {
      try Self.style.applying(
        CaptionFill(top: "#FFFFFF", bottom: "#FFFFFF", gradient: false, border: "green"))
    }
  }

  @Test func singleFillDrawsOneColourOnEveryFaceRow() throws {
    let fill = CaptionFill(top: "#FF0000", bottom: "#0000FF", gradient: false)
    var overlay = try Self.overlay(fill: fill)
    let pixels = MotionCaptionRendererTests.pixels(try #require(overlay.layers(at: 3).first).bitmap)
    #expect(pixels.contains([255, 0, 0, 255]))
    #expect(!pixels.contains([0, 0, 255, 255]))
  }

  @Test func drawsEveryTitleWithTheViewersShadow() throws {
    var overlay = try Self.overlay(
      shadow: CaptionShadow(colour: "#FFFF00", offsetY: 24, sigma: 0, opacity: 1))
    let pixels = try #require(overlay.layers(at: 3).first).bitmap
    #expect(MotionCaptionRendererTests.pixels(pixels).contains([255, 255, 0, 255]))
    var hidden = try Self.overlay(shadow: CaptionShadow(opacity: 0))
    let without = try #require(hidden.layers(at: 3).first).bitmap
    #expect(without.height < pixels.height)
  }

  @Test func keepsOnlyTheCurrentStateOfEachVisibleTitle() throws {
    var overlay = try Self.overlay()
    #expect(try overlay.layers(at: 0).count == 1)
    // A four-frame title is whole from its start (see `visible(at:)`), so the next frame draws
    // nothing new.
    #expect(try overlay.layers(at: 1).count == 1)
    #expect(overlay.drawn == 1)
    let both = try overlay.layers(at: 2)
    #expect(both.count == 2)
    #expect(overlay.drawn == 2)
    #expect(both[0].rect == both[0].bitmap.rect)
    #expect(try overlay.layers(at: 3).count == 2)
    #expect(overlay.drawn == 2)
    #expect(try overlay.layers(at: 4).count == 1)
    #expect(overlay.states.keys.sorted() == [1])
    #expect(try overlay.layers(at: 9).isEmpty)
    #expect(overlay.states.isEmpty)
    // Seeking back lays the title out again.
    #expect(try overlay.layers(at: 0).count == 1)
    #expect(overlay.drawn == 3)
  }

  @Test func aTypeOnTitleRedrawsOnlyWhenItsGraphemesChange() throws {
    // A span long enough keeps its onsets, so the whole-line dwell never flattens the reveal.
    let title = MotionCaptionTitle(
      text: "あいうえお", startFrame: 0, endFrame: 30, x: 0, y: 0,
      graphemeFrames: [0, 6, 12, 18, 24])
    var overlay = try CaptionOverlay(
      titles: [title], style: Self.style, fill: nil, shadow: nil, canvasWidth: 320,
      canvasHeight: 320)
    #expect(try overlay.layers(at: 1).count == 1)
    #expect(overlay.drawn == 1)
    #expect(try overlay.layers(at: 6).count == 1)
    #expect(overlay.drawn == 2)
    #expect(try overlay.layers(at: 7).count == 1)
    #expect(overlay.drawn == 2)
  }

  @Test func drawsAFrameAsTheMovieComposesIt() throws {
    var overlay = try Self.overlay()
    let space = try #require(MotionCaptionBitmap.videoColorSpace)
    let context = try #require(
      CGContext(
        data: nil, width: 320, height: 320, bitsPerComponent: 8, bytesPerRow: 320 * 4,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    try overlay.draw(frame: 3, in: context)
    let image = try #require(context.makeImage())
    let bytes = [UInt8](try #require(image.dataProvider?.data as Data?))
    var expectedOverlay = try Self.overlay()
    let straight = CaptionFrame.composite(
      try expectedOverlay.layers(at: 3).map(\.bitmap), width: 320, height: 320)
    // Opaque pixels survive premultiplication unchanged.
    let opaque = stride(from: 0, to: straight.count, by: 4).filter { straight[$0 + 3] == 255 }
    #expect(!opaque.isEmpty)
    #expect(opaque.allSatisfy { Array(bytes[$0..<($0 + 4)]) == Array(straight[$0..<($0 + 4)]) })
  }

  @Test func drawsEachSpeakersTitlesInItsOwnColours() throws {
    let red = CaptionFill(top: "#FF0000", bottom: "#FF0000", gradient: false)
    let green = CaptionFill(top: "#00FF00", bottom: "#00FF00", gradient: false)
    let titles = [
      MotionCaptionTitle(
        text: "口", startFrame: 0, endFrame: 4, x: -80, y: 0, graphemeFrames: [0], speaker: "a"),
      MotionCaptionTitle(
        text: "口", startFrame: 0, endFrame: 4, x: 80, y: 0, graphemeFrames: [0], speaker: "b"),
      MotionCaptionTitle(text: "口", startFrame: 0, endFrame: 4, x: 0, y: -90, graphemeFrames: [0]),
    ]
    var overlay = try CaptionOverlay(
      titles: titles, style: Self.style, fill: green, speakerFills: ["a": red],
      canvasWidth: 320, canvasHeight: 320)
    let pixels = try overlay.layers(at: 0).map { MotionCaptionRendererTests.pixels($0.bitmap) }
    #expect(pixels[0].contains([255, 0, 0, 255]) && !pixels[0].contains([0, 255, 0, 255]))
    #expect(pixels[1].contains([0, 255, 0, 255]) && !pixels[1].contains([255, 0, 0, 255]))
    #expect(pixels[2].contains([0, 255, 0, 255]))
    var plain = try CaptionOverlay(
      titles: titles, style: Self.style, speakerFills: ["a": red], canvasWidth: 320,
      canvasHeight: 320)
    let unfilled = try plain.layers(at: 0).map { MotionCaptionRendererTests.pixels($0.bitmap) }
    // Without `fill`, other speakers keep the style's own gradient.
    #expect(!unfilled[1].contains([0, 255, 0, 255]) && !unfilled[1].contains([255, 0, 0, 255]))
    #expect(unfilled[1] != pixels[1] && unfilled[0] == pixels[0])
    #expect(throws: CaptionRenderError.self) {
      try CaptionOverlay(
        titles: titles, style: Self.style,
        speakerFills: ["a": CaptionFill(top: "red", bottom: "#000000", gradient: true)],
        canvasWidth: 320, canvasHeight: 320)
    }
  }

  @Test func refusesInvalidInput() {
    let bad = MotionCaptionTitle(
      text: "", startFrame: 0, endFrame: 1, x: 0, y: 0, graphemeFrames: [])
    #expect(throws: CaptionRenderError.self) {
      try CaptionOverlay(titles: [bad], style: Self.style, canvasWidth: 320, canvasHeight: 320)
    }
    #expect(throws: CaptionRenderError.self) {
      try Self.overlay(fill: CaptionFill(top: "#FF0000", bottom: "nope", gradient: true))
    }
    #expect(throws: CaptionRenderError.invalid("Invalid caption shadow")) {
      try Self.overlay(shadow: CaptionShadow(opacity: 2))
    }
  }
}

struct CaptionFrameTests {
  static func bitmap(x: Int, y: Int, _ rgba: [UInt8]) -> MotionCaptionBitmap {
    MotionCaptionBitmap(originX: x, originY: y, width: 1, height: 1, rgba: rgba)
  }

  @Test func composesOverlappingTitlesWithStraightAlpha() {
    let canvas = CaptionFrame.composite(
      [Self.bitmap(x: 0, y: 0, [30, 20, 10, 128]), Self.bitmap(x: 0, y: 0, [200, 100, 0, 128])],
      width: 1, height: 1)
    #expect(canvas == [143, 73, 3, 192])
  }

  @Test func copiesTheFirstLayerAndClipsToTheCanvas() throws {
    let canvas = CaptionFrame.composite(
      [
        Self.bitmap(x: 1, y: 0, [9, 8, 7, 6]), Self.bitmap(x: 2, y: 0, [1, 1, 1, 1]),
        Self.bitmap(x: 0, y: 1, [1, 1, 1, 1]), Self.bitmap(x: 0, y: 0, [5, 5, 5, 0]),
      ], width: 2, height: 1)
    #expect(canvas == [0, 0, 0, 0, 9, 8, 7, 6])
    let image = try CaptionFrame.image(
      [Self.bitmap(x: 0, y: 0, [9, 8, 7, 6])], width: 2, height: 1)
    #expect((image.width, image.height, image.alphaInfo) == (2, 1, .last))
  }
}
