import Foundation

/// `--self-check-effect-shadow`: reports the effect box's real shadow logic and measures the
/// rendered overlay, so the shadow value can be changed and verified mechanically in seconds.
extension SelfCheck {
    @MainActor
    static func effectShadowCheck() -> Int32 {
        setvbuf(stdout, nil, _IOLBF, 0)
        var failures = 0
        func report(_ name: String, _ ok: Bool, _ detail: String) {
            if !ok { failures += 1 }
            print("self-check-effect-shadow \(ok ? "PASS" : "FAIL") \(name) \(detail)")
        }
        var effect = ClipEffect()
        effect.shadowDistance = 12
        effect.shadowBlur = 28
        guard let base = EffectRenderer.shadowProbe(effect: effect) else {
            report("probe", false, "render failed")
            print("self-check-effect-shadow FAIL failures=1")
            return 1
        }
        report(
            "logic", base.offsetY == -3 && base.blurPx == 7,
            "distance=\(base.distance) blur=\(base.blur) offsetY=\(base.offsetY) blurPx=\(base.blurPx)")
        report(
            "no-black-border", base.opaqueDarkEdgePixels == 0,
            "opaqueDarkEdgePixels=\(base.opaqueDarkEdgePixels)")
        let baseExtent = max(base.lowerShadowExtent, base.upperShadowExtent)
        report(
            "shadow-visible", baseExtent > 0,
            "extent=\(baseExtent) lower=\(base.lowerShadowExtent) upper=\(base.upperShadowExtent)"
                + " peak=\(max(base.lowerShadowPeakAlpha, base.upperShadowPeakAlpha))")

        var wider = effect
        wider.shadowDistance = 28
        wider.shadowBlur = 40
        guard let large = EffectRenderer.shadowProbe(effect: wider) else {
            report("large-probe", false, "render failed")
            print("self-check-effect-shadow FAIL failures=1")
            return 1
        }
        let largeExtent = max(large.lowerShadowExtent, large.upperShadowExtent)
        report(
            "adjustable",
            large.offsetY < base.offsetY && large.blurPx > base.blurPx && largeExtent > baseExtent,
            "baseExtent=\(baseExtent) largeExtent=\(largeExtent) offsetY=\(large.offsetY)"
                + " blurPx=\(large.blurPx)")

        var disabled = effect
        disabled.shadowEnabled = false
        if let off = EffectRenderer.shadowProbe(effect: disabled) {
            let offExtent = max(off.lowerShadowExtent, off.upperShadowExtent)
            report("disabled", offExtent == 0, "extent=\(offExtent)")
        } else {
            report("disabled", false, "render failed")
        }
        print("self-check-effect-shadow \(failures == 0 ? "PASS" : "FAIL") failures=\(failures)")
        return failures == 0 ? 0 : 1
    }
}
