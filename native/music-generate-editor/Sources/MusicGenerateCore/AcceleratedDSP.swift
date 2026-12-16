import Accelerate
import Foundation

/// Vectorised audio primitives shared by assembly, mixdown and analysis.
///
/// Everything here is a straight vDSP translation of the scalar loops the app started with, so
/// the results stay numerically the same while running several samples per instruction.
public enum AcceleratedDSP {
    /// `target[i] = target[i] * targetGain + source[i] * sourceGain`.
    public static func blend(
        target: UnsafeMutablePointer<Float>,
        source: UnsafePointer<Float>,
        count: Int,
        targetGain: Float,
        sourceGain: Float
    ) {
        guard count > 0 else { return }
        var targetScale = targetGain
        var sourceScale = sourceGain
        vDSP_vsmul(target, 1, &targetScale, target, 1, vDSP_Length(count))
        vDSP_vsma(source, 1, &sourceScale, target, 1, target, 1, vDSP_Length(count))
    }

    /// `target[i] += source[i]`.
    public static func add(
        target: UnsafeMutablePointer<Float>,
        source: UnsafePointer<Float>,
        count: Int
    ) {
        guard count > 0 else { return }
        vDSP_vadd(target, 1, source, 1, target, 1, vDSP_Length(count))
    }

    /// `data[i] *= factor`.
    public static func scale(_ data: UnsafeMutablePointer<Float>, by factor: Float, count: Int) {
        guard count > 0 else { return }
        var scale = factor
        vDSP_vsmul(data, 1, &scale, data, 1, vDSP_Length(count))
    }

    /// `target[i] = source[i]`.
    public static func copy(
        target: UnsafeMutablePointer<Float>, source: UnsafePointer<Float>, count: Int
    ) {
        guard count > 0 else { return }
        memcpy(target, source, count * MemoryLayout<Float>.stride)
    }

    /// `data[i] = 0`.
    public static func zero(_ data: UnsafeMutablePointer<Float>, count: Int) {
        guard count > 0 else { return }
        vDSP_vclr(data, 1, vDSP_Length(count))
    }

    /// Crossfade `count` samples out of a ramp of `fade` samples starting at `offset`:
    /// `out[i] = head[i] * (1 - w) + tail[i] * w`, `w = (offset + i) / fade`.
    ///
    /// `out` may alias `head` or `tail`, which is how `concat` mixes a join in place.
    public static func crossfade(
        head: UnsafePointer<Float>,
        tail: UnsafePointer<Float>,
        out: UnsafeMutablePointer<Float>,
        count: Int,
        fade: Int,
        offset: Int = 0
    ) {
        guard count > 0, fade > 0 else { return }
        let length = vDSP_Length(count)
        var start = Float(offset) / Float(fade)
        var step = Float(1) / Float(fade)
        var weights = [Float](repeating: 0, count: count)
        var difference = [Float](repeating: 0, count: count)
        vDSP_vramp(&start, &step, &weights, 1, length)
        // vDSP_vsub computes second - first, so this is tail - head; then head + difference * weight.
        vDSP_vsub(head, 1, tail, 1, &difference, 1, length)
        vDSP_vmul(difference, 1, weights, 1, out, 1, length)
        vDSP_vadd(out, 1, head, 1, out, 1, length)
    }

    /// Root mean square of `count` samples.
    public static func rms(_ data: UnsafePointer<Float>, count: Int) -> Float {
        guard count > 0 else { return 0 }
        var sumOfSquares: Float = 0
        vDSP_svesq(data, 1, &sumOfSquares, vDSP_Length(count))
        return sqrt(sumOfSquares / Float(count))
    }

    /// Largest magnitude in `count` samples.
    public static func peak(_ data: UnsafePointer<Float>, count: Int) -> Float {
        guard count > 0 else { return 0 }
        var value: Float = 0
        vDSP_maxmgv(data, 1, &value, vDSP_Length(count))
        return value
    }

    /// `data[i] = tanh(data[i] * drive) / tanh(drive)`, the channel strip's drive stage.
    public static func drive(_ data: UnsafeMutablePointer<Float>, by drive: Float, count: Int) {
        guard count > 0, drive > 1 else { return }
        var drive = drive
        let normalisation = tanh(drive)
        vDSP_vsmul(data, 1, &drive, data, 1, vDSP_Length(count))
        vvtanhf(data, data, [Int32(count)])
        var inverse = Float(1) / normalisation
        vDSP_vsmul(data, 1, &inverse, data, 1, vDSP_Length(count))
    }

    /// `data[i] = round(data[i] * steps) / steps`, the channel strip's bitcrush stage.
    public static func bitcrush(
        _ data: UnsafeMutablePointer<Float>, steps: Float, count: Int
    ) {
        guard count > 0, steps > 0 else { return }
        var steps = steps
        var inverse = Float(1) / steps
        let length = vDSP_Length(count)
        vDSP_vsmul(data, 1, &steps, data, 1, length)
        // Adding and removing 1.5·2^23 rounds to the nearest integer (round-to-even) in place.
        var magic: Float = 12_582_912
        vDSP_vsadd(data, 1, &magic, data, 1, length)
        var minusMagic: Float = -12_582_912
        vDSP_vsadd(data, 1, &minusMagic, data, 1, length)
        vDSP_vsmul(data, 1, &inverse, data, 1, length)
    }
}
