import CaptionRender
import Foundation

/// The face-anchored crop window for a zoom factor: a smaller window centred on the face the
/// delivery's face track observed at that frame, enlarged to the output frame (user, 2026-12-23).
/// Zoom 1.0 means no crop; the whole frame is kept.
enum FaceCrop {
    /// The window at playback seconds for zoom, or nil when the zoom is 1.0 (no crop).
    static func window(
        zoom: Double, frame: (width: Int, height: Int), faces: CaptionFaces?, seconds: Double
    ) -> CropWindow? {
        let z = CropWindow.clampedZoom(zoom)
        guard z > 1.0 else { return nil }
        let rate = Double(max(1, faces?.rate ?? 30))
        let frameIndex = Int((max(0, seconds) * rate).rounded())
        return window(zoom: z, frame: frame, faces: faces, frameIndex: frameIndex)
    }

    /// The window at delivery frameIndex for zoom; nil at zoom 1.0 or a frame too small to crop.
    static func window(
        zoom: Double, frame: (width: Int, height: Int), faces: CaptionFaces?, frameIndex: Int
    ) -> CropWindow? {
        let z = CropWindow.clampedZoom(zoom)
        guard z > 1.0, frame.width > 2, frame.height > 2 else { return nil }
        let face = faces.flatMap { faceBox($0, at: frameIndex) }
        let centerX = face.map { $0.x + $0.w / 2 } ?? Double(frame.width) / 2
        let centerY = face.map { $0.y + $0.h / 2 } ?? Double(frame.height) / 2
        return window(zoom: z, center: (centerX, centerY), frame: frame)
    }

    /// The window at zoom around a source-pixel centre, clamped inside the frame.
    static func window(
        zoom: Double, center: (x: Double, y: Double), frame: (width: Int, height: Int)
    ) -> CropWindow? {
        guard frame.width > 2, frame.height > 2 else { return nil }
        let z = CropWindow.clampedZoom(zoom)
        let width = min(frame.width, even(max(2, Int((Double(frame.width) / z).rounded()))))
        let height = min(frame.height, even(max(2, Int((Double(frame.height) / z).rounded()))))
        let x = min(
            max(0, Int((center.x - Double(width) / 2).rounded())), max(0, frame.width - width))
        let y = min(
            max(0, Int((center.y - Double(height) / 2).rounded())), max(0, frame.height - height))
        return CropWindow(x: x, y: y, width: width, height: height)
    }

    /// The face box held at frameIndex: the nearest sample at or before it (held until the next
    /// observation), the largest face first; nil when no face was observed.
    static func faceBox(_ faces: CaptionFaces, at frameIndex: Int) -> CaptionFaces.Box? {
        let samples = faces.samples
        guard !samples.isEmpty else { return nil }
        var low = 0
        var high = samples.count - 1
        var found: CaptionFaces.Sample?
        while low <= high {
            let mid = (low + high) / 2
            if samples[mid].frame <= frameIndex {
                found = samples[mid]
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        let sample = found ?? samples[0]
        let boxes = sample.boxes ?? [sample.box].compactMap { $0 }
        return boxes.max { area($0) < area($1) }
    }

    private static func area(_ box: CaptionFaces.Box) -> Double {
        max(0, box.w) * max(0, box.h)
    }

    /// One crop rect per output frame for ranges under group, nil when the group does not
    /// crop (zoom 1.0 everywhere). Progress is reported as (frames done, frames total).
    static func track(
        ranges: [ExportRange], group: ExportGroup, frame: (width: Int, height: Int),
        faces: CaptionFaces?, rate: Int, progress: ((Int, Int) -> Void)? = nil
    ) -> [CaptionCropRect]? {
        guard group.cropEnabled else { return nil }
        let zoomed = ranges.contains { effectiveZoom(group: group, range: $0) > 1.0 }
        guard zoomed, frame.width > 2, frame.height > 2 else { return nil }
        let fps = max(1, rate)
        var total = 0
        for range in ranges {
            let start = Int((range.start * Double(fps)).rounded())
            let end = Int((range.end * Double(fps)).rounded())
            total += max(0, end - start)
        }
        var track: [CaptionCropRect] = []
        track.reserveCapacity(total)
        var done = 0
        let step = max(1, total / 100)
        for range in ranges {
            let start = Int((range.start * Double(fps)).rounded())
            let end = Int((range.end * Double(fps)).rounded())
            let zoom = effectiveZoom(group: group, range: range)
            let windows = smoothedWindows(
                frames: start..<max(start, end), zoomAt: { _ in zoom }, frame: frame, faces: faces)
            for window in windows {
                track.append(
                    CaptionCropRect(
                        x: window.x, y: window.y, width: window.width, height: window.height))
                done += 1
                if done == total || done % step == 0 {
                    progress?(done, total)
                }
            }
        }
        return track
    }

    /// The whole movie's smooth crop track for the selected group: one window per frame, nil
    /// when the group's crop is off or every zoom is 1.0. Used by playback's video composition
    /// so only the original footage zooms and the player stays whole (user, 2026-12-23).
    static func playbackTrack(
        frameCount: Int, frame: (width: Int, height: Int), faces: CaptionFaces?, group: ExportGroup
    ) -> [CropWindow]? {
        guard group.cropEnabled, frameCount > 0, frame.width > 2, frame.height > 2 else {
            return nil
        }
        let fps = max(1, faces?.rate ?? 30)
        let schedule: [(start: Int, end: Int, zoom: Double)] = group.ranges.map { range in
            (
                Int((range.start * Double(fps)).rounded()),
                Int((range.end * Double(fps)).rounded()),
                effectiveZoom(group: group, range: range)
            )
        }
        let groupZoom = max(1.0, group.cropZoom)
        func zoomAt(_ frameIndex: Int) -> Double {
            if let found = schedule.last(where: { $0.start <= frameIndex && frameIndex < $0.end }) {
                return found.zoom
            }
            return groupZoom
        }
        let anyZoom = schedule.contains { $0.zoom > 1.0 } || groupZoom > 1.0
        guard anyZoom else { return nil }
        return smoothedWindows(
            frames: 0..<frameCount, zoomAt: zoomAt, frame: frame, faces: faces)
    }

    /// Smoothly moving windows for frames: face centres are interpolated between the observed
    /// samples and eased with an exponential filter, so a face moving between observations does
    /// not step the picture (user, 2026-12-23).
    static func smoothedWindows(
        frames: Range<Int>, zoomAt: (Int) -> Double, frame: (width: Int, height: Int),
        faces: CaptionFaces?
    ) -> [CropWindow] {
        let centers = faceCenters(faces)
        let maxGap = max(1, Int((Double(faces?.rate ?? 30) * 0.5).rounded()))
        var result: [CropWindow] = []
        result.reserveCapacity(frames.count)
        var smoothCenter: (x: Double, y: Double)?
        var smoothZoom: Double?
        let centerAlpha = 0.15
        let zoomAlpha = 0.2
        for index in frames {
            let raw =
                faceCenter(at: index, centers: centers, maxGap: maxGap)
                ?? (Double(frame.width) / 2, Double(frame.height) / 2)
            let zoom = max(1.0, zoomAt(index))
            // Clamp the target before easing, so crossing a frame edge does not step the window.
            let target = clampedCenter(raw, zoom: zoom, frame: frame)
            if var c = smoothCenter, var z = smoothZoom {
                c.x += (target.x - c.x) * centerAlpha
                c.y += (target.y - c.y) * centerAlpha
                z += (zoom - z) * zoomAlpha
                smoothCenter = c
                smoothZoom = z
            } else {
                smoothCenter = target
                smoothZoom = zoom
            }
            let smoothed = smoothZoom ?? zoom
            if smoothed <= 1.0005 {
                result.append(
                    CropWindow(x: 0, y: 0, width: frame.width, height: frame.height))
            } else if let window = window(
                zoom: smoothed, center: smoothCenter ?? target, frame: frame)
            {
                result.append(window)
            } else {
                result.append(
                    CropWindow(x: 0, y: 0, width: frame.width, height: frame.height))
            }
        }
        return result
    }

    /// One centre per sample. With side-by-side characters the largest face wins, and a face
    /// of comparable size near the previous choice is kept so the crop does not jump between
    /// the two when their scores swap (user, 2026-12-24).
    private static func faceCenters(_ faces: CaptionFaces?)
        -> [(frame: Int, x: Double, y: Double)]
    {
        guard let faces else { return [] }
        var found: [(frame: Int, x: Double, y: Double)] = []
        var primary: (box: CaptionFaces.Box, centre: (x: Double, y: Double), area: Double)?
        var primaryFrame = 0
        var challenger: (centre: (x: Double, y: Double), samples: Int)?
        var challengerFrame = 0
        // A second character at another place must persist before it replaces the tracked one;
        // a brief miss of the primary face holds the track instead of jumping to that face.
        let confirmSamples = 8
        for sample in faces.samples {
            let rawBoxes = sample.boxes ?? [sample.box].compactMap { $0 }
            // A box clipped by the frame edge is not a reliable face centre; fall back to the
            // last recognised frames instead of centring on the edge (user, 2026-12-26, 0:12).
            let boxes = rawBoxes.filter {
                $0.x > 0.5 && $0.x + $0.w < Double(faces.width) - 0.5
                    && $0.y > 0.5 && $0.y + $0.h < Double(faces.height) - 0.5
            }
            guard !boxes.isEmpty else { continue }
            // A face that left the frame or was lost for a while must be reacquired when it
            // returns instead of holding a stale primary forever (user, 2026-12-28).
            if primary != nil, sample.frame - primaryFrame > confirmSamples * 2 {
                primary = nil
                challenger = nil
            }
            let ranked = boxes.map { (box: $0, area: area($0)) }
            if let current = primary {
                let reach = max(current.box.w, current.box.h) * 0.3
                let near = ranked.filter { item in
                    item.area >= current.area * 0.2
                        && item.area <= current.area * 4
                        && hypot(
                            item.box.x + item.box.w / 2 - current.centre.x,
                            item.box.y + item.box.h / 2 - current.centre.y) <= reach
                }
                if let best = near.min(by: {
                    distance($0.box, to: current.centre) < distance($1.box, to: current.centre)
                }) {
                    let centre = (
                        x: best.box.x + best.box.w / 2, y: best.box.y + best.box.h / 2
                    )
                    primary = (box: best.box, centre: centre, area: best.area)
                    primaryFrame = sample.frame
                    challenger = nil
                    found.append((sample.frame, centre.x, centre.y))
                    continue
                }
                let farReach = max(current.box.w, current.box.h) * 1.1
                if let far = ranked.max(by: { $0.area < $1.area }),
                    far.area >= current.area * 0.2, far.area <= current.area * 4
                {
                    let centre = (
                        x: far.box.x + far.box.w / 2, y: far.box.y + far.box.h / 2
                    )
                    let farDistance = hypot(
                        centre.x - current.centre.x, centre.y - current.centre.y)
                    let currentShape = current.box.w / max(1, current.box.h)
                    let farShape = far.box.w / max(1, far.box.h)
                    let sameShape =
                        max(currentShape / farShape, farShape / currentShape) <= 1.5
                    // A similar-shaped detection far across the frame after a detection gap
                    // is a false positive (chat/panel), not the tracked character; only a
                    // recent observation may move the primary face directly.
                    let recent = sample.frame - primaryFrame <= confirmSamples * 2
                    let sameFace =
                        sameShape && recent && farDistance <= farReach
                        && far.area >= current.area * 0.6
                        && far.area <= current.area * 1.6
                    if sameFace {
                        primary = (box: far.box, centre: centre, area: far.area)
                        primaryFrame = sample.frame
                        challenger = nil
                            found.append((sample.frame, centre.x, centre.y))
                        continue
                    }
                    // The challenger follows a moving character across consecutive samples;
                    // a long gap resets it so false detections on separate scenes cannot add up.
                    let challengerReach = reach * 1.5
                    if farDistance <= farReach {
                        if let pending = challenger,
                            sample.frame - challengerFrame <= confirmSamples * 2,
                            hypot(pending.centre.x - centre.x, pending.centre.y - centre.y)
                                <= challengerReach
                        {
                            challenger = (centre: centre, samples: pending.samples + 1)
                        } else {
                            challenger = (centre: centre, samples: 1)
                        }
                        challengerFrame = sample.frame
                        if let pending = challenger, pending.samples >= confirmSamples {
                            primary = (box: far.box, centre: centre, area: far.area)
                            primaryFrame = sample.frame
                            challenger = nil
                            found.append((sample.frame, centre.x, centre.y))
                        }
                    } else {
                        challenger = nil
                    }
                } else {
                    challenger = nil
                }
                continue
            }
            if let best = ranked.max(by: { $0.area < $1.area }) {
                let centre = (x: best.box.x + best.box.w / 2, y: best.box.y + best.box.h / 2)
                primary = (box: best.box, centre: centre, area: best.area)
                primaryFrame = sample.frame
                found.append((sample.frame, centre.x, centre.y))
            }
        }
        return found
    }

    private static func distance(_ box: CaptionFaces.Box, to point: (x: Double, y: Double))
        -> Double
    {
        let dx = box.x + box.w / 2 - point.x
        let dy = box.y + box.h / 2 - point.y
        return dx * dx + dy * dy
    }

    private static func faceCenter(
        at frameIndex: Int, centers: [(frame: Int, x: Double, y: Double)], maxGap: Int = 15
    ) -> (x: Double, y: Double)? {
        guard !centers.isEmpty else { return nil }
        if frameIndex <= centers[0].frame { return (centers[0].x, centers[0].y) }
        if frameIndex >= centers[centers.count - 1].frame {
            let last = centers[centers.count - 1]
            return (last.x, last.y)
        }
        var low = 0
        var high = centers.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if centers[mid].frame <= frameIndex {
                low = mid
            } else {
                high = mid
            }
        }
        let left = centers[low]
        let right = centers[high]
        // A long gap means the face was not detected, not that it walked slowly across the
        // frame; interpolating it pans the camera over motionless footage.
        if right.frame - left.frame > maxGap { return (left.x, left.y) }
        let span = Double(max(1, right.frame - left.frame))
        let t = Double(frameIndex - left.frame) / span
        return (left.x + (right.x - left.x) * t, left.y + (right.y - left.y) * t)
    }

    /// A centred average of the nearby primary samples: removes frame jitter without the lag
    /// that left the character off-centre during movement.
    private static func easedCenter(
        at frameIndex: Int, centers: [(frame: Int, x: Double, y: Double)], radius: Int = 2,
        maxGap: Int = 15
    ) -> (x: Double, y: Double)? {
        guard !centers.isEmpty else { return nil }
        var sumX = 0.0
        var sumY = 0.0
        var count = 0
        for offset in -radius...radius {
            if let centre = faceCenter(
                at: frameIndex + offset, centers: centers, maxGap: maxGap)
            {
                sumX += centre.x
                sumY += centre.y
                count += 1
            }
        }
        return count > 0 ? (sumX / Double(count), sumY / Double(count)) : nil
    }

    private static func clampedCenter(
        _ center: (x: Double, y: Double), zoom: Double, frame: (width: Int, height: Int)
    ) -> (x: Double, y: Double) {
        let z = max(1.0, zoom.isFinite ? zoom : 1.0)
        let width = min(frame.width, even(max(2, Int((Double(frame.width) / z).rounded()))))
        let height = min(frame.height, even(max(2, Int((Double(frame.height) / z).rounded()))))
        let minX = Double(width) / 2
        let maxX = Double(frame.width) - Double(width) / 2
        let minY = Double(height) / 2
        let maxY = Double(frame.height) - Double(height) / 2
        return (
            min(max(center.x, minX), maxX),
            min(max(center.y, minY), maxY)
        )
    }

    /// A 9:16 crop inside the content around center, with an optional extra zoom multiplier
    /// (1.0 = the largest 9:16 window inside the content). No background is generated.
    static func verticalWindow(
        zoom: Double, center: (x: Double, y: Double), frame: (width: Int, height: Int),
        content: CGRect? = nil
    ) -> CropWindow? {
        guard frame.width > 2, frame.height > 2 else { return nil }
        let frameRect = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
        let clipped = content?.intersection(frameRect) ?? frameRect
        let area = clipped.isNull || clipped.width < 2 || clipped.height < 2 ? frameRect : clipped
        let minX = Int(area.minX.rounded(.down))
        let maxX = Int(area.maxX.rounded(.up))
        let minY = Int(area.minY.rounded(.down))
        let maxY = Int(area.maxY.rounded(.up))
        let areaW = max(2, maxX - minX)
        let areaH = max(2, maxY - minY)
        let z = CropWindow.clampedZoom(zoom)
        let unitW = 18
        let unitH = 32
        let baseUnits = max(1, min(areaW / unitW, areaH / unitH))
        let units = max(1, min(baseUnits, Int((Double(baseUnits) / z).rounded())))
        // A face near a side cannot be centred by a window wider than twice its distance to
        // that side: clamping x then leaves it off-centre (user, 2026-12-26, 1:00:37). Zoom
        // in just enough to keep the requested centre inside the frame.
        let w = min(areaW, units * unitW)
        let h = min(areaH, units * unitH)
        // Keep the requested zoom and pan only as far as the frame allows: no background fill.
        let x = min(max(minX, Int((center.x - Double(w) / 2).rounded())), max(minX, maxX - w))
        let y = min(max(minY, Int((center.y - Double(h) / 2).rounded())), max(minY, maxY - h))
        return CropWindow(x: x, y: y, width: w, height: h)
    }

    /// The vertical crop window at playback seconds around the tracked face, matching the
    /// playback track's face anchor (user, 2026-12-28).
    static func verticalWindow(
        at seconds: Double, zoom: Double, frame: (width: Int, height: Int),
        faces: CaptionFaces?, content: CGRect? = nil
    ) -> CropWindow? {
        let fps = max(1, faces?.rate ?? 30)
        let maxGap = max(1, Int((Double(fps) * 0.5).rounded()))
        let index = Int((max(0, seconds) * Double(fps)).rounded())
        let defaultCenter =
            content.map { (Double($0.midX), Double($0.midY)) }
            ?? (Double(frame.width) / 2, Double(frame.height) / 2)
        let center =
            easedCenter(at: index, centers: faceCenters(faces), maxGap: maxGap) ?? defaultCenter
        return verticalWindow(zoom: zoom, center: center, frame: frame, content: content)
    }

    /// One vertical crop rect per output frame for export ranges.
    static func verticalTrack(
        ranges: [ExportRange], group: ExportGroup, frame: (width: Int, height: Int),
        faces: CaptionFaces?, rate: Int, content: CGRect? = nil,
        progress: ((Int, Int) -> Void)? = nil
    ) -> [CaptionCropRect]? {
        guard frame.width > 2, frame.height > 2 else { return nil }
        let fps = max(1, rate)
        let maxGap = max(1, Int((Double(fps) * 0.5).rounded()))
        let centers = faceCenters(faces)
        var total = 0
        for range in ranges {
            let start = Int((range.start * Double(fps)).rounded())
            let end = Int((range.end * Double(fps)).rounded())
            total += max(0, end - start)
        }
        var track: [CaptionCropRect] = []
        track.reserveCapacity(total)
        var done = 0
        let step = max(1, total / 100)
        var smoothCenter: (x: Double, y: Double)?
        for range in ranges {
            let start = Int((range.start * Double(fps)).rounded())
            let end = Int((range.end * Double(fps)).rounded())
            let zoom = CropWindow.clampedZoom(range.cropZoom ?? group.cropZoom)
            for index in start..<max(start, end) {
                let defaultCenter =
                    content.map {
                        (Double($0.midX), Double($0.midY))
                    } ?? (Double(frame.width) / 2, Double(frame.height) / 2)
                let raw =
                    easedCenter(at: index, centers: centers, maxGap: maxGap) ?? defaultCenter
                if var current = smoothCenter {
                    current.x += (raw.x - current.x) * 0.15
                    current.y += (raw.y - current.y) * 0.15
                    smoothCenter = current
                } else {
                    smoothCenter = raw
                }
                let center = smoothCenter ?? raw
                let window =
                    verticalWindow(
                        zoom: zoom, center: center, frame: frame, content: content)
                    ?? CropWindow(x: 0, y: 0, width: frame.width, height: frame.height)
                track.append(
                    CaptionCropRect(
                        x: window.x, y: window.y, width: window.width, height: window.height))
                done += 1
                if done == total || done % step == 0 { progress?(done, total) }
            }
        }
        return track
    }

    /// The whole movie's smooth vertical crop track for playback.
    static func verticalPlaybackTrack(
        frameCount: Int, frame: (width: Int, height: Int), faces: CaptionFaces?, group: ExportGroup,
        content: CGRect? = nil
    ) -> [CropWindow]? {
        guard frameCount > 0, frame.width > 2, frame.height > 2 else { return nil }
        let fps = max(1, faces?.rate ?? 30)
        let maxGap = max(1, Int((Double(fps) * 0.5).rounded()))
        let centers = faceCenters(faces)
        let schedule: [(start: Int, end: Int, zoom: Double)] = group.ranges.map { range in
            (
                Int((range.start * Double(fps)).rounded()),
                Int((range.end * Double(fps)).rounded()),
                CropWindow.clampedZoom(range.cropZoom ?? group.cropZoom)
            )
        }
        let groupZoom = CropWindow.clampedZoom(group.cropZoom)
        func zoomAt(_ frameIndex: Int) -> Double {
            if let found = schedule.last(where: { $0.start <= frameIndex && frameIndex < $0.end }) {
                return found.zoom
            }
            return groupZoom
        }
        var result: [CropWindow] = []
        result.reserveCapacity(frameCount)
        var smoothCenter: (x: Double, y: Double)?
        let defaultCenter =
            content.map {
                (Double($0.midX), Double($0.midY))
            } ?? (Double(frame.width) / 2, Double(frame.height) / 2)
        for index in 0..<frameCount {
            let raw =
                easedCenter(at: index, centers: centers, maxGap: maxGap) ?? defaultCenter
            if var current = smoothCenter {
                current.x += (raw.x - current.x) * 0.15
                current.y += (raw.y - current.y) * 0.15
                smoothCenter = current
            } else {
                smoothCenter = raw
            }
            let center = smoothCenter ?? raw
            result.append(
                verticalWindow(
                    zoom: zoomAt(index), center: center, frame: frame, content: content)
                    ?? CropWindow(x: 0, y: 0, width: frame.width, height: frame.height))
        }
        return result
    }

    static func effectiveZoom(group: ExportGroup, range: ExportRange) -> Double {
        guard group.cropEnabled else { return 1.0 }
        return CropWindow.clampedZoom(range.cropZoom ?? group.cropZoom)
    }

    private static func even(_ value: Int) -> Int { max(2, value - value % 2) }
}
