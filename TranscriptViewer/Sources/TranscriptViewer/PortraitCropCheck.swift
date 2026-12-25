import Foundation

extension SelfCheck {
    /// `--self-check-portrait-crop [MOVIE]`: proves the live crop window, the 9:16 geometry,
    /// smooth tracking interpolation and — when MOVIE is given — that the crop excludes the
    /// movie's black letterbox bars.
    static func portraitCropCheck(movie: URL? = nil) async -> Int32 {
        var failures = 0
        let frame = (width: 1080, height: 1920)
        let state = CropPlaybackState()
        if let window = FaceCrop.verticalWindow(zoom: 1.5, center: (540, 960), frame: frame) {
            state.setLive(window)
            if state.window(at: 1.0) != window {
                print("self-check-portrait-crop FAIL live window was not returned")
                failures += 1
            }
        } else {
            print("self-check-portrait-crop FAIL no crop window was computed")
            failures += 1
        }
        if let vertical = FaceCrop.verticalWindow(
            zoom: 1.0, center: (960, 540), frame: (width: 1920, height: 1080))
        {
            if vertical.width * 16 != vertical.height * 9 {
                print("self-check-portrait-crop FAIL landscape window is not 9:16")
                failures += 1
            }
        } else {
            print("self-check-portrait-crop FAIL no vertical window")
            failures += 1
        }
        let smooth = CropPlaybackState()
        let start = CropWindow(x: 0, y: 0, width: 608, height: 1080)
        let target = CropWindow(x: 200, y: 0, width: 608, height: 1080)
        smooth.setLive(start)
        smooth.setLive(target, at: 1.0, duration: 0.5)
        if smooth.window(at: 1.0)?.x != 0 || smooth.window(at: 1.25)?.x != 100
            || smooth.window(at: 1.5)?.x != 200
        {
            print("self-check-portrait-crop FAIL live crop jumps instead of smoothing")
            failures += 1
        }
        let group = ExportGroup(name: "1", cropEnabled: true, cropZoom: 1.5)
        let model = ExportModel()
        if model.effectiveCropGroup(group, active: true) == nil {
            print("self-check-portrait-crop FAIL export crop group was refused")
            failures += 1
        }
        model.liveCropEnabled = true
        model.exportCropEnabled = true
        if !model.liveCropEnabled || !model.exportCropEnabled {
            print("self-check-portrait-crop FAIL toggles did not persist in memory")
            failures += 1
        }
        model.verticalCropEnabled = true
        model.setGroupCropZoom(1.08)
        let kept108 = abs((model.groups.first?.cropZoom ?? 0) - 1.08) < 0.0001
        let baseWindow = FaceCrop.verticalWindow(
            zoom: 1.0, center: (960, 540), frame: (width: 1920, height: 1080))
        let zoom108 = FaceCrop.verticalWindow(
            zoom: 1.08, center: (960, 540), frame: (width: 1920, height: 1080))
        if !kept108 || CropWindow.zoomRange != 0.1...2.0 || CropWindow.defaultZoom != 1.0
            || baseWindow == zoom108
        {
            print("self-check-portrait-crop FAIL crop scale 1.08 was not kept or not used")
            failures += 1
        }
        if let movie {
            if let size = await CropSettings.frameSize(of: movie) {
                let bounds = await CropContent.bounds(of: movie)
                let content = bounds?.rect(in: size)
                let rect = content ?? CGRect(x: 0, y: 0, width: size.width, height: size.height)
                if let window = FaceCrop.verticalWindow(
                    zoom: 1.0, center: (Double(rect.midX), Double(rect.midY)),
                    frame: size, content: content)
                {
                    let inside =
                        Double(window.x) >= rect.minX - 0.5
                        && Double(window.y) >= rect.minY - 0.5
                        && Double(window.x + window.width) <= rect.maxX + 0.5
                        && Double(window.y + window.height) <= rect.maxY + 0.5
                    let landscape = rect.width > rect.height
                    let shape = window.width * 16 == window.height * 9
                    if !inside || !shape {
                        print(
                            "self-check-portrait-crop FAIL crop keeps black bars or has the wrong shape"
                                + " content=\(rect) window=\(window)")
                        failures += 1
                    }
                    print(
                        "self-check-portrait-crop movie=\(movie.lastPathComponent)"
                            + " frame=\(size.width)x\(size.height)"
                            + " content=\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))"
                            + " window=\(window.x),\(window.y),\(window.width),\(window.height)")
                    if landscape,
                        let zoomed = FaceCrop.verticalWindow(
                            zoom: 1.5, center: (Double(rect.midX), Double(rect.midY)),
                            frame: size, content: content)
                    {
                        let moved =
                            zoomed.width < window.width
                            && Double(zoomed.y) > rect.minY + 0.5
                            && Double(zoomed.y + zoomed.height) < rect.maxY - 0.5
                        if !moved {
                            print(
                                "self-check-portrait-crop FAIL zoom 1.5 did not move the top and"
                                    + " bottom inside the content: \(zoomed)")
                            failures += 1
                        }
                        print(
                            "self-check-portrait-crop zoomed=1.5"
                                + " window=\(zoomed.x),\(zoomed.y),\(zoomed.width),\(zoomed.height)"
                        )
                    }
                } else {
                    print("self-check-portrait-crop FAIL no movie vertical window")
                    failures += 1
                }
            } else {
                print("self-check-portrait-crop FAIL cannot read movie frame size")
                failures += 1
            }
        }
        print("self-check-portrait-crop \(failures == 0 ? "PASS" : "FAIL") failures=\(failures)")
        return failures == 0 ? 0 : 1
    }
}
