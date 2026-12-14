import CoreVideo
import FlutterMacOS
import Foundation

/// Zero-copy `FlutterTexture` sharing the latest `IOSurface`-backed `CVPixelBuffer` directly
/// with Flutter's Metal compositor at 60fps — zero pixel bytes ever enter Dart!
final class PreviewTextureBridge: NSObject, FlutterTexture {
  private weak var textureRegistry: FlutterTextureRegistry?
  private(set) var textureId: Int64 = -1

  private let bufferLock = NSLock()
  private var latestPixelBuffer: CVPixelBuffer?

  init(textureRegistry: FlutterTextureRegistry) {
    self.textureRegistry = textureRegistry
    super.init()
    self.textureId = textureRegistry.register(self)
  }

  deinit {
    if textureId >= 0 {
      textureRegistry?.unregisterTexture(textureId)
    }
  }

  /// Publishes a newly decoded & processed `IOSurface` `CVPixelBuffer` to the Flutter preview texture.
  func publishFrame(_ pixelBuffer: CVPixelBuffer) {
    bufferLock.lock()
    latestPixelBuffer = pixelBuffer
    bufferLock.unlock()

    let id = textureId
    if id >= 0 {
      DispatchQueue.main.async { [weak self] in
        self?.textureRegistry?.textureFrameAvailable(id)
      }
    }
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    bufferLock.lock()
    let buf = latestPixelBuffer
    bufferLock.unlock()
    guard let buf else { return nil }
    return Unmanaged.passRetained(buf)
  }

  /// Generates an `IOSurface`-backed 1280x720 BGRA studio preview slate so local preview and
  /// `CMIOExtension` Sink output can be exercised immediately during onboarding diagnostics.
  static func makeDiagnosticTestFrame(tick: UInt64) -> CVPixelBuffer? {
    let width = 1280
    let height = 720
    let attrs: [CFString: Any] = [
      kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
      kCVPixelBufferMetalCompatibilityKey: true,
    ]
    var pb: CVPixelBuffer?
    guard
      CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        kCVPixelFormatType_32BGRA,
        attrs as CFDictionary,
        &pb
      ) == kCVReturnSuccess, let pb
    else {
      return nil
    }

    CVPixelBufferLockBaseAddress(pb, [])
    defer { CVPixelBufferUnlockBaseAddress(pb, []) }
    guard let base = CVPixelBufferGetBaseAddress(pb) else { return pb }
    let stride = CVPixelBufferGetBytesPerRow(pb)
    let ptr = base.assumingMemoryBound(to: UInt8.self)
    let phase = Int(tick % 240)

    for y in 0..<height {
      let row = ptr.advanced(by: y * stride)
      let gradB = UInt8(24 + (y * 36) / height)
      let gradG = UInt8(18 + (y * 22) / height)
      for x in 0..<width {
        let pulse = ((x + phase * 6) % 160) < 4
        let px = x * 4
        row[px + 0] = pulse ? 245 : gradB
        row[px + 1] = pulse ? 158 : gradG
        row[px + 2] = pulse ? 66 : 16
        row[px + 3] = 255
      }
    }
    return pb
  }
}
