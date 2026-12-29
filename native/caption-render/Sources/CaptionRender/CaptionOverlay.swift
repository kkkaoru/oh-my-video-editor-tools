import CoreGraphics
import Foundation

/// One visible caption on a frame: its image and where it lies on the canvas.
public struct CaptionLayer: Sendable {
  public let bitmap: MotionCaptionBitmap
  public let image: CGImage
  /// Canvas pixels, origin at the top left.
  public var rect: CGRect { bitmap.rect }
}

/// The captions of one canvas for live playback: titles are laid out only while they show and
/// each keeps only its current (visible graphemes) bitmap, so memory stays bounded by the
/// titles on screen at once, however long the plan.
///
/// To look like the burned delivery, show each layer's `image` as is (do not re-tag or
/// convert it: its `videoColorSpace` is the space AVFoundation decodes the video in) at `rect`
/// scaled by the same factor as the video's canvas. Opaque pixels then match the burned video;
/// partly transparent edges differ slightly, because the burned path blends straight alpha on
/// the encoded code values while the window server blends in its own working space.
public struct CaptionOverlay {
  struct State {
    let renderer: MotionCaptionRenderer
    var visible: Int
    var layer: CaptionLayer
  }

  public let titles: [MotionCaptionTitle]
  public let style: MotionCaptionStyle
  public let fill: CaptionFill?
  /// The Viewer's shadow for every title; nil keeps each style's own.
  public let shadow: CaptionShadow?
  /// Face colours per `MotionCaptionTitle.speaker`, over `fill` for that speaker's titles.
  public let speakerFills: [String: CaptionFill]
  /// Drawn under the captions on every frame by `draw(frame:in:)`: the nameplate and speaker
  /// icons (`CaptionUnderlay.bitmap`); `layers(at:)` leaves it to the caller.
  public let underlay: MotionCaptionBitmap?
  public let canvasWidth: Int
  public let canvasHeight: Int
  /// Speaker icons drawn under the titles on their own frames (`CaptionSpeakerIcons.spanIcons`).
  public var spanIcons: [CaptionSpanIcon] = []
  var states: [Int: State] = [:]
  /// Bitmaps drawn so far (cache misses).
  public private(set) var drawn = 0

  /// `fill` replaces every title's face colours (its own style's included); nil keeps them.
  /// `shadow` replaces every title's shadow (its own style's included); nil keeps them.
  /// `speakerFills` gives a speaker's titles their own colours instead (multiple speakers;
  /// titles without a speaker, or of a speaker not listed, use `fill`).
  public init(
    titles: [MotionCaptionTitle], style: MotionCaptionStyle, fill: CaptionFill? = nil,
    shadow: CaptionShadow? = nil, speakerFills: [String: CaptionFill] = [:],
    underlay: MotionCaptionBitmap? = nil, canvasWidth: Int, canvasHeight: Int
  ) throws {
    try style.validate()
    try shadow?.validate()
    for chosen in [fill].compactMap({ $0 }) + speakerFills.values {
      _ = try style.applying(chosen)
    }
    for title in titles { try title.validate() }
    self.titles = titles
    self.style = style
    self.fill = fill
    self.shadow = shadow
    self.speakerFills = speakerFills
    self.underlay = underlay
    self.canvasWidth = canvasWidth
    self.canvasHeight = canvasHeight
  }

  /// The plan's titles re-broken for the style that draws them.
  ///
  /// A subtitle preset states a face size of its own, so the breaks measured at the plan's size
  /// no longer fit: a larger face runs past the safe width, a smaller one wraps short (user,
  /// 2026-12-11). A title drawn at the size it was wrapped at is kept as it is, so a title with
  /// its own style is untouched by a preset that only changes the plan's. Every character keeps
  /// its own onset frame; a break the plan did not have takes the frame of the character before
  /// it. A title's place and alignment are unchanged, so a caption stays where it was while its
  /// lines re-fit.
  static func rewrapped(
    _ titles: [MotionCaptionTitle], plan: CaptionPlan, style: MotionCaptionStyle
  ) -> [MotionCaptionTitle] {
    titles.map { title in
      let drawn = title.style ?? style
      guard drawn.fontSize != (title.style ?? plan.style).fontSize else { return title }
      let spoken = Array(title.text).enumerated().filter { $0.element != "\n" }
        .map { (character: $0.element, frame: title.graphemeFrames[$0.offset]) }
      // `iconColumn` already carries the left margin, so an icon's room is not cut twice.
      let room =
        if let icon = CaptionPlacement.iconBox(of: title, plan: plan) {
          Double(plan.width) - Double(plan.safeRight ?? 0)
            - (CaptionPlacement.iconColumn(plan) + Double(icon[2]) + CaptionPlacement.iconGap)
        } else {
          Double(plan.width) - Double(plan.safeLeft ?? 0) - Double(plan.safeRight ?? 0)
        }
      let fits = { (line: [Character]) in
        line.reduce(0.0) { $0 + CaptionPlacement.em($1) } * drawn.fontSize <= room
      }
      // A planned line that still fits the drawn face keeps the plan's break: re-flowing the
      // whole title put `ね` alone on a second line (user, 2026-12-14). Only a line the face no
      // longer fits is broken again.
      let lines = title.text.split(separator: "\n", omittingEmptySubsequences: false).flatMap {
        planned in
        let characters = Array(planned)
        return fits(characters) ? [characters] : CaptionEdits.broken(characters, fits: fits)
      }
      let text = lines.map { String($0) }.joined(separator: "\n")
      guard text != title.text else { return title }
      // One onset per character, the breaks included: a break takes the frame of the character
      // it follows, so the type-on reveal never waits on a line it cannot show.
      var frames: [Int] = []
      var next = spoken.makeIterator()
      for (index, line) in lines.enumerated() {
        for _ in line { frames.append(next.next()?.frame ?? title.startFrame) }
        if index < lines.count - 1 { frames.append(frames.last ?? title.startFrame) }
      }
      return MotionCaptionTitle(
        text: text, startFrame: title.startFrame, endFrame: title.endFrame, x: title.x,
        y: title.y, graphemeFrames: frames, style: title.style, alignment: title.alignment,
        speaker: title.speaker)
    }
  }

  /// One face top in the drawn canvas at the title's frames. A vertical face-anchored crop
  /// centres the face, so a face of height h at zoom z has top H/2 - h*z/2; zoom 1 keeps its
  /// source top. The earliest (highest) face over the title wins so no frame overlaps a face.
  static func faceTop(
    _ faces: CaptionFaces, startFrame: Int, endFrame: Int, zoom: Double, canvasHeight: Double
  ) -> Double? {
    let samples = faces.samples
    guard !samples.isEmpty else { return nil }
    var low = 0
    var high = samples.count
    while low < high {
      let mid = (low + high) / 2
      if samples[mid].frame < startFrame { low = mid + 1 } else { high = mid }
    }
    var index = max(0, low - 1)
    var best: Double?
    while index < samples.count && samples[index].frame <= endFrame {
      let boxes = samples[index].boxes ?? [samples[index].box].compactMap { $0 }
      for box in boxes where box.y > 0 {
        let top = zoom > 1.0001 ? canvasHeight / 2 - box.h * zoom / 2 : box.y
        best = best.map { min($0, top) } ?? top
      }
      index += 1
    }
    return best
  }

  /// Lift a caption block above any face it would cover at the drawn size. A vertical crop
  /// moves and enlarges the face; the block is moved up to the same 60 px face gap used by
  /// `aboveFace` and shrunk only when the safe zone above the face is too short.
  static func avoidingFaces(
    _ titles: [MotionCaptionTitle], plan: CaptionPlan, style: MotionCaptionStyle,
    faces: CaptionFaces?, verticalCropZoom: Double
  ) -> [MotionCaptionTitle] {
    guard let faces, !faces.samples.isEmpty else { return titles }
    let height = Double(plan.height)
    let zoom = verticalCropZoom.isFinite ? max(1.0, verticalCropZoom) : 1.0
    let safeTop = Double(plan.safeTop ?? Int((height / 10).rounded()))
    let lineHeight = 150.0 / 82.95580110497238
    let lineAdvance = 1.448
    let ascent = 1.16
    // The gap and padding are calibrated on the 1920-pixel reference canvas; scale them with
    // the plan so a supersampled or downscaled export keeps the Viewer's geometry.
    let referenceScale = max(Double(plan.width), Double(plan.height)) / 1920.0
    let padding = 24.0 * referenceScale
    let faceGap = 60.0 * referenceScale
    return titles.map { title in
      let own = title.style ?? style
      let lines = Double(title.text.count { $0 == "\n" } + 1)
      let box = lineHeight * own.fontSize + (lines - 1) * lineAdvance * own.fontSize
      let top = height / 2 - title.y - padding - ascent * own.fontSize
      guard let face = faceTop(
        faces, startFrame: title.startFrame, endFrame: title.endFrame, zoom: zoom,
        canvasHeight: height)
      else { return title }
      let limit = face - faceGap
      if top + box <= limit { return title }
      var chosen = own
      var chosenBox = box
      if limit - safeTop > 0 && chosenBox > limit - safeTop {
        let scale = max(0.35, (limit - safeTop) / chosenBox)
        chosen = own.scaled(by: scale)
        chosenBox = lineHeight * chosen.fontSize + (lines - 1) * lineAdvance * chosen.fontSize
      }
      let newTop = max(safeTop, limit - chosenBox)
      let newY = height / 2 - (newTop + padding + ascent * chosen.fontSize)
      return MotionCaptionTitle(
        text: title.text, startFrame: title.startFrame, endFrame: title.endFrame, x: title.x,
        y: newY, graphemeFrames: title.graphemeFrames,
        style: chosen == own ? title.style : chosen, alignment: title.alignment,
        speaker: title.speaker)
    }
  }

  /// The plan's titles on its canvas, placed by `layout` (`faces` is needed by `aboveFace`).
  /// nil keeps the titles where they are: pass it only for a plan already resolved
  /// (`CaptionPlacement.resolve`); a version-2 plan as written needs at least `.plan` for its
  /// stacking. A version-2 plan's speakers are drawn in their own colours unless
  /// `speakerFills` says otherwise. `style` draws the plan's titles in another registered
  /// style (a subtitle preset) instead of the plan's own.
  public init(
    plan: CaptionPlan, layout: CaptionLayout? = nil, faces: CaptionFaces? = nil,
    style: MotionCaptionStyle? = nil, fill: CaptionFill? = nil, shadow: CaptionShadow? = nil,
    speakerFills: [String: CaptionFill] = [:], underlay: MotionCaptionBitmap? = nil,
    verticalCropZoom: Double = 1
  ) throws {
    let placed = try layout.map {
      try CaptionPlacement.resolve(plan: plan, layout: $0, faces: faces)
    }
    let plan = placed ?? plan
    let drawn = style ?? plan.style
    // A title the placement shrank carries its own style (the plan's, at its smaller face).
    // Drawn in a chosen style (a preset) it must keep the preset's look and only its face size:
    // the title's own style would draw it in style 20 (user, 2026-12-20, 75Qi 1:10:00.247).
    let reflowed = Self.rewrapped(plan.titles, plan: plan, style: drawn)
    let titles = Self.avoidingFaces(
      reflowed, plan: plan, style: drawn, faces: faces, verticalCropZoom: verticalCropZoom
    ).map { title in
      guard style != nil, let own = title.style else { return title }
      return title.styled(drawn.scaled(by: own.fontSize / plan.style.fontSize))
    }
    try self.init(
      titles: titles, style: drawn,
      fill: fill, shadow: shadow,
      speakerFills: plan.speakerFills().merging(speakerFills) { $1 }, underlay: underlay,
      canvasWidth: plan.width,
      canvasHeight: plan.height)
  }

  /// The captions showing on `frame`, in title order (later ones are drawn on top), without the
  /// titles at the indices in `hiding`.
  public mutating func layers(at frame: Int, hiding: Set<Int> = []) throws -> [CaptionLayer] {
    // A hidden title takes its icon with it: an icon never shows without its caption.
    let covered = titles.enumerated().filter {
      hiding.contains($0.offset)
        && ($0.element.startFrame..<$0.element.endFrame).contains(frame)
    }.map { ($0.element.startFrame, $0.element.endFrame) }
    var shown = spanIcons.filter { span in
      span.shows(at: frame)
        && !covered.contains { $0.0 >= span.startFrame && $0.0 < span.endFrame }
    }.map(\.layer)
    for (index, title) in titles.enumerated() {
      let visible = title.visible(at: frame)
      guard visible > 0, !hiding.contains(index) else {
        states[index] = nil
        continue
      }
      if var state = states[index] {
        if state.visible != visible {
          state.layer = try layer(state.renderer, visible: visible)
          state.visible = visible
          states[index] = state
        }
        shown.append(state.layer)
        continue
      }
      let renderer = try MotionCaptionRenderer(
        title, style: try resolved(title.style ?? style, speaker: title.speaker),
        canvasWidth: canvasWidth, canvasHeight: canvasHeight, shadow: shadow)
      let layer = try layer(renderer, visible: visible)
      states[index] = State(renderer: renderer, visible: visible, layer: layer)
      shown.append(layer)
    }
    return shown
  }

  /// Draws `frame`'s captions, composited exactly as the burned movie's frame, into a context
  /// of the canvas size (CoreGraphics converts `MotionCaptionBitmap.videoColorSpace` to the context's space).
  public mutating func draw(frame: Int, in context: CGContext) throws {
    let bitmaps = (underlay.map { [$0] } ?? []) + (try layers(at: frame).map(\.bitmap))
    let image = try CaptionFrame.image(bitmaps, width: canvasWidth, height: canvasHeight)
    context.draw(image, in: CGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight))
  }

  func resolved(_ style: MotionCaptionStyle, speaker: String?) throws -> MotionCaptionStyle {
    guard let chosen = speaker.flatMap({ speakerFills[$0] }) ?? fill else { return style }
    return try style.applying(chosen)
  }

  mutating func layer(_ renderer: MotionCaptionRenderer, visible: Int) throws -> CaptionLayer {
    let bitmap = try renderer.bitmap(visible: visible)
    drawn += 1
    return CaptionLayer(bitmap: bitmap, image: try bitmap.image())
  }
}
