import Accelerate
import Foundation
import Metal

/// A Metal compute path for the bulk per-sample arithmetic in a mixdown.
///
/// The shader is compiled once from source, so the app stays a plain Swift binary with no
/// build-time `.metallib`. Small buffers stay on the CPU because the copy to the GPU would
/// cost more than the arithmetic; when no Metal device is available the Accelerate path runs
/// instead, so a render never fails for lack of a GPU.
public enum MetalMix {
    /// Below this many samples per channel the GPU copy outweighs the vector work.
    public static let threshold = 4096

    private struct Gains {
        var target: Float
        var source: Float
    }

    private static let shader = """
        #include <metal_stdlib>
        using namespace metal;

        struct Gains {
            float target;
            float source;
        };

        kernel void blend(
            device float *target [[buffer(0)]],
            const device float *source [[buffer(1)]],
            constant Gains &gains [[buffer(2)]],
            uint id [[thread_position_in_grid]]
        ) {
            target[id] = target[id] * gains.target + source[id] * gains.source;
        }
        """

    private final class Pipeline: @unchecked Sendable {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let state: MTLComputePipelineState

        init(device: MTLDevice, queue: MTLCommandQueue, state: MTLComputePipelineState) {
            self.device = device
            self.queue = queue
            self.state = state
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: Result<Pipeline, Error>?

    /// Test seams: let tests drive the no-GPU, missing-shader and cached-failure paths.
    nonisolated(unsafe) static var deviceProvider: () -> MTLDevice? = {
        MTLCreateSystemDefaultDevice()
    }
    nonisolated(unsafe) static var shaderSource = shader
    static func resetPipelineCache() {
        lock.lock()
        cached = nil
        lock.unlock()
    }

    private static func pipeline() -> Pipeline? {
        lock.lock()
        defer { lock.unlock() }
        if let cached {
            if case .success(let pipeline) = cached { return pipeline }
            return nil
        }
        do {
            guard let device = deviceProvider(),
                let queue = device.makeCommandQueue()
            else {
                throw NSError(
                    domain: "MetalMix", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "no Metal device"])
            }
            let library = try device.makeLibrary(source: shaderSource, options: nil)
            guard let function = library.makeFunction(name: "blend") else {
                throw NSError(
                    domain: "MetalMix", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "blend shader is missing"])
            }
            let state = try device.makeComputePipelineState(function: function)
            let pipeline = Pipeline(device: device, queue: queue, state: state)
            cached = .success(pipeline)
            return pipeline
        } catch {
            cached = .failure(error)
            return nil
        }
    }

    /// `target[i] = target[i] * targetGain + source[i] * sourceGain`.
    ///
    /// Returns true when the GPU ran it; false means the Accelerate path did.
    @discardableResult
    public static func blend(
        target: UnsafeMutablePointer<Float>,
        source: UnsafePointer<Float>,
        count: Int,
        targetGain: Float,
        sourceGain: Float
    ) -> Bool {
        let bytes = count * MemoryLayout<Float>.stride
        guard count >= threshold, let pipeline = pipeline(),
            let targetBuffer = pipeline.device.makeBuffer(
                length: bytes, options: .storageModeShared),
            let sourceBuffer = pipeline.device.makeBuffer(
                bytes: source, length: bytes, options: .storageModeShared),
            let command = pipeline.queue.makeCommandBuffer(),
            let encoder = command.makeComputeCommandEncoder()
        else {
            AcceleratedDSP.blend(
                target: target, source: source, count: count, targetGain: targetGain,
                sourceGain: sourceGain)
            return false
        }
        memcpy(targetBuffer.contents(), target, bytes)
        var gains = Gains(target: targetGain, source: sourceGain)
        encoder.setComputePipelineState(pipeline.state)
        encoder.setBuffer(targetBuffer, offset: 0, index: 0)
        encoder.setBuffer(sourceBuffer, offset: 0, index: 1)
        encoder.setBytes(&gains, length: MemoryLayout<Gains>.stride, index: 2)
        let width = min(
            pipeline.state.maxTotalThreadsPerThreadgroup, 256)
        encoder.dispatchThreads(
            MTLSize(width: count, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        memcpy(target, targetBuffer.contents(), bytes)
        return true
    }
}
