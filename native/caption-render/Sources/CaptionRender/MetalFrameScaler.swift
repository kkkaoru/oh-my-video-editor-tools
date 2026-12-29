import CoreVideo
import Foundation
import Metal
import MetalPerformanceShaders

/// Hardware-accelerated BGRA frame scaling with Metal Performance Shaders. The exporter streams
/// one frame at a time through a pixel-buffer pool; this reuses one command queue and texture
/// cache, and flushes textures after each frame so memory stays bounded. Returns false when
/// Metal is unavailable or the frame cannot be bridged, so callers fall back to vImage.
final class MetalFrameScaler: @unchecked Sendable {
  static let shared: MetalFrameScaler? = MetalFrameScaler()

  private let queue: MTLCommandQueue
  private let scale: MPSImageLanczosScale
  private let cache: CVMetalTextureCache

  private init?() {
    guard let device = MTLCreateSystemDefaultDevice(),
      let queue = device.makeCommandQueue()
    else { return nil }
    let scale = MPSImageLanczosScale(device: device)
    var created: CVMetalTextureCache?
    guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &created)
      == kCVReturnSuccess, let cache = created
    else { return nil }
    self.queue = queue
    self.scale = scale
    self.cache = cache
  }

  func scale(source: CVPixelBuffer, to destination: CVPixelBuffer) -> Bool {
    let sourceWidth = CVPixelBufferGetWidth(source)
    let sourceHeight = CVPixelBufferGetHeight(source)
    let targetWidth = CVPixelBufferGetWidth(destination)
    let targetHeight = CVPixelBufferGetHeight(destination)
    guard sourceWidth > 0, sourceHeight > 0, targetWidth > 0, targetHeight > 0 else {
      return false
    }
    var sourceCV: CVMetalTexture?
    var targetCV: CVMetalTexture?
    let sourceStatus = CVMetalTextureCacheCreateTextureFromImage(
      kCFAllocatorDefault, cache, source, nil, .bgra8Unorm,
      sourceWidth, sourceHeight, 0, &sourceCV)
    let targetStatus = CVMetalTextureCacheCreateTextureFromImage(
      kCFAllocatorDefault, cache, destination, nil, .bgra8Unorm,
      targetWidth, targetHeight, 0, &targetCV)
    guard sourceStatus == kCVReturnSuccess, targetStatus == kCVReturnSuccess,
      let sourceCV, let targetCV,
      let sourceTexture = CVMetalTextureGetTexture(sourceCV),
      let targetTexture = CVMetalTextureGetTexture(targetCV),
      let command = queue.makeCommandBuffer()
    else { return false }
    scale.encode(
      commandBuffer: command, sourceTexture: sourceTexture, destinationTexture: targetTexture)
    command.commit()
    command.waitUntilCompleted()
    let completed = command.status == .completed
    CVMetalTextureCacheFlush(cache, 0)
    return completed
  }
}
