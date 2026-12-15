import CoreImage
import CoreVideo
import FlutterMacOS
import Foundation
import Metal

/// Zero-copy `FlutterTexture` sharing the latest `IOSurface`-backed `CVPixelBuffer` directly
/// with Flutter's Metal compositor at 60fps — zero pixel bytes ever enter Dart!
///
/// NOTE: Flutter's macOS `FlutterTexture` Metal renderer requires `kCVPixelFormatType_32BGRA`.
/// `VideoToolboxDecoder` and `FrameProcessorPipeline` output `NV12` (`420v`) for `CMIOExtension`;
/// this bridge GPU-converts incoming `NV12` buffers into a pooled `IOSurface`-backed `32BGRA`
/// pixel buffer on Metal so live camera preview always renders smoothly.
final class PreviewTextureBridge: NSObject, FlutterTexture {
  private weak var textureRegistry: FlutterTextureRegistry?
  private var registryProvider: (() -> FlutterTextureRegistry?)?
  private(set) var textureId: Int64 = -1

  private let bufferLock = NSLock()
  private var latestPixelBuffer: CVPixelBuffer?

  private let convertLock = NSLock()
  private let ciContext: CIContext
  private var bgraPool: CVPixelBufferPool?
  private var bgraPoolWidth: Int = 0
  private var bgraPoolHeight: Int = 0

  init(
    textureRegistry: FlutterTextureRegistry? = nil,
    registryProvider: (() -> FlutterTextureRegistry?)? = nil
  ) {
    self.textureRegistry = textureRegistry
    self.registryProvider = registryProvider
    if let dev = MTLCreateSystemDefaultDevice() {
      self.ciContext = CIContext(
        mtlDevice: dev,
        options: [
          .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB) as Any,
          .cacheIntermediates: false,
        ]
      )
    } else {
      self.ciContext = CIContext()
    }
    super.init()
  }

  deinit {
    if textureId > 0 {
      textureRegistry?.unregisterTexture(textureId)
    }
  }

  /// Registers this `FlutterTexture` on the platform (main) thread once the Flutter engine is live.
  /// `FlutterTextureRegistry.register(_:)` returns `0` if called before the engine starts (e.g.
  /// inside `MainFlutterWindow.awakeFromNib()`), so callers must treat `<= 0` as unregistered and
  /// retry once Dart is running.
  @discardableResult
  func ensureRegistered(using registry: FlutterTextureRegistry? = nil) -> Int64 {
    if textureId > 0 {
      return textureId
    }
    let resolvedRegistry = registry ?? textureRegistry ?? registryProvider?()
    guard let resolvedRegistry else {
      return -1
    }
    let registeredId = resolvedRegistry.register(self)
    if registeredId > 0 {
      textureRegistry = resolvedRegistry
      textureId = registeredId
      NSLog("LensBridge PreviewTextureBridge: registered FlutterTexture id=\(registeredId)")
      bufferLock.lock()
      let hasBufferedFrame = latestPixelBuffer != nil
      bufferLock.unlock()
      if hasBufferedFrame {
        resolvedRegistry.textureFrameAvailable(registeredId)
      }
      return registeredId
    }
    NSLog("LensBridge PreviewTextureBridge: register(self) returned \(registeredId) (engine not ready)")
    textureId = -1
    return -1
  }

  /// Publishes a newly decoded & processed `IOSurface` `CVPixelBuffer` to the Flutter preview texture.
  func publishFrame(_ pixelBuffer: CVPixelBuffer) {
    let displayBuffer: CVPixelBuffer
    if CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA {
      displayBuffer = pixelBuffer
    } else if let converted = convertToBgraSurface(pixelBuffer) {
      displayBuffer = converted
    } else {
      displayBuffer = pixelBuffer
    }

    bufferLock.lock()
    latestPixelBuffer = displayBuffer
    bufferLock.unlock()

    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      let id = self.textureId > 0 ? self.textureId : self.ensureRegistered()
      if id > 0 {
        self.textureRegistry?.textureFrameAvailable(id)
      }
    }
  }

  private func convertToBgraSurface(_ src: CVPixelBuffer) -> CVPixelBuffer? {
    let width = CVPixelBufferGetWidth(src)
    let height = CVPixelBufferGetHeight(src)
    guard width > 0 && height > 0 else { return nil }

    convertLock.lock()
    defer { convertLock.unlock() }

    if bgraPool == nil || bgraPoolWidth != width || bgraPoolHeight != height {
      let poolAttrs: [CFString: Any] = [
        kCVPixelBufferPoolMinimumBufferCountKey: 3
      ]
      let bufferAttrs: [CFString: Any] = [
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey: width,
        kCVPixelBufferHeightKey: height,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        kCVPixelBufferMetalCompatibilityKey: true,
      ]
      var created: CVPixelBufferPool?
      if CVPixelBufferPoolCreate(
        kCFAllocatorDefault,
        poolAttrs as CFDictionary,
        bufferAttrs as CFDictionary,
        &created
      ) == kCVReturnSuccess {
        bgraPool = created
        bgraPoolWidth = width
        bgraPoolHeight = height
      }
    }

    guard let pool = bgraPool else { return nil }
    var dst: CVPixelBuffer?
    guard
      CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dst) == kCVReturnSuccess,
      let dst
    else {
      return nil
    }

    let ciImage = CIImage(cvPixelBuffer: src)
    ciContext.render(
      ciImage,
      to: dst,
      bounds: CGRect(x: 0, y: 0, width: width, height: height),
      colorSpace: CGColorSpace(name: CGColorSpace.sRGB)
    )
    return dst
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
