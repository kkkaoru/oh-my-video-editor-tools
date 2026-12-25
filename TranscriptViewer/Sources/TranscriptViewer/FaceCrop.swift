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
        var result: [CropWindow] = []
        result.reserveCapacity(frames.count)
        var smoothCenter: (x: Double, y: Double)?
        var smoothZoom: Double?
        let centerAlpha = 0.15
        let zoomAlpha = 0.2
        for index in frames {
            let raw =
                faceCenter(at: index, centers: centers)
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
        var previous: (x: Double, y: Double)?
        for sample in faces.samples {
            let boxes = sample.boxes ?? [sample.box].compactMap { $0 }
            guard !boxes.isEmpty else { continue }
            let largest = boxes.map(area).max() ?? 0
            let candidates = boxes.filter { area($0) >= largest * 0.8 }
            let chosen: CaptionFaces.Box
            if let previous,
                let nearest = candidates.min(by: {
                    distance($0, to: previous) < distance($1, to: previous)
                })
            {
                chosen = nearest
            } else {
                chosen = candidates.max { area($0) < area($1) } ?? boxes[0]
            }
            let centre = (x: chosen.x + chosen.w / 2, y: chosen.y + chosen.h / 2)
            found.append((sample.frame, centre.x, centre.y))
            previous = centre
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
        at frameIndex: Int, centers: [(frame: Int, x: Double, y: Double)]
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
        let span = Double(max(1, right.frame - left.frame))
        let t = Double(frameIndex - left.frame) / span
        return (left.x + (right.x - left.x) * t, left.y + (right.y - left.y) * t)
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
        let w = min(areaW, units * unitW)
        let h = min(areaH, units * unitH)
        let x = min(max(minX, Int((center.x - Double(w) / 2).rounded())), max(minX, maxX - w))
        let y = min(max(minY, Int((center.y - Double(h) / 2).rounded())), max(minY, maxY - h))
        return CropWindow(x: x, y: y, width: w, height: h)
    }

    /// One vertical crop rect per output frame for export ranges.
    static func verticalTrack(
        ranges: [ExportRange], group: ExportGroup, frame: (width: Int, height: Int),
        faces: CaptionFaces?, rate: Int, content: CGRect? = nil,
        progress: ((Int, Int) -> Void)? = nil
    ) -> [CaptionCropRect]? {
        guard frame.width > 2, frame.height > 2 else { return nil }
        let fps = max(1, rate)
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
                let raw = faceCenter(at: index, centers: centers) ?? defaultCenter
                if var c = smoothCenter {
                    c.x += (raw.x - c.x) * 0.15
                    c.y += (raw.y - c.y) * 0.15
                    smoothCenter = c
                } else {
                    smoothCenter = raw
                }
                let window =
                    verticalWindow(
                        zoom: zoom, center: smoothCenter ?? raw, frame: frame, content: content)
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
            let raw = faceCenter(at: index, centers: centers) ?? defaultCenter
            if var c = smoothCenter {
                c.x += (raw.x - c.x) * 0.15
                c.y += (raw.y - c.y) * 0.15
                smoothCenter = c
            } else {
                smoothCenter = raw
            }
            result.append(
                verticalWindow(
                    zoom: zoomAt(index), center: smoothCenter ?? raw, frame: frame,
                    content: content)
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
