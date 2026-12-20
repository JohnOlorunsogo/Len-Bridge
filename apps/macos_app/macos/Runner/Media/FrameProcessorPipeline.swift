import CoreImage
import CoreImage.CIFilterBuiltins
import CoreMedia
import CoreVideo
import Foundation
import Metal
import MetalFX
import VideoToolbox
import Vision

/// Configurable Apple Silicon Neural Engine & Metal Continuity effects configuration.
struct MacContinuityEffectsState: Equatable {
  var portraitBokeh: Bool = false
  var portraitBlurStrength: Double = 0.65
  var studioLight: Bool = false
  var studioLightIntensity: Double = 0.55
  var centerStage: Bool = false
  var deskView: Bool = false
  var deskViewTiltDeg: Double = 28.0
  var superResolution4k: Bool = false
  var mirrorHorizontal: Bool = false

  var hasAnyActiveEffect: Bool {
    portraitBokeh || studioLight || centerStage || deskView || superResolution4k || mirrorHorizontal
  }
}

/// GPU-resident Apple Neural Engine / Metal / CoreImage / MetalFX Continuity frame processor:
/// - Orientation & selfie mirror
/// - Center Stage (15 Hz `VNDetectFaceRectanglesRequest` + critically damped spring crop)
/// - Desk View (`0.5x` Ultra-Wide `CIPerspectiveCorrection` homography warp)
/// - Portrait Bokeh (`VNGeneratePersonSegmentationRequest` + masked depth blur)
/// - Studio Light (subject relighting & ambient background dim)
/// - MetalFX (`MTLFXSpatialScaler`) 1080p -> 4K spatial super-resolution upscaling
final class FrameProcessorPipeline {
  private let metalDevice: MTLDevice?
  private let commandQueue: MTLCommandQueue?
  private let ciContext: CIContext
  private var textureCache: CVMetalTextureCache?

  private let stateLock = NSLock()
  private var effects = MacContinuityEffectsState()
  /// Resolution of the format the consuming app selected on the virtual camera's source stream.
  private var outputWidth = 1920
  private var outputHeight = 1080

  /// Serializes `processFrame`. It is called from the VideoToolbox output callback and from the
  /// diagnostic test-pattern timer on a global queue; the tracking state, cached Vision mask,
  /// reused `VNGeneratePersonSegmentationRequest`, pixel-buffer pools and MetalFX scaler below
  /// are all mutated per frame and are not thread-safe.
  private let frameLock = NSLock()

  // Center Stage 15 Hz Vision face tracking + critically damped spring state
  private var frameCounter: UInt64 = 0
  private var targetCropNormalized = CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0)
  private var currentCropNormalized = CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0)

  // Cached segmentation mask for Portrait / Studio Light
  private var latestPersonMaskImage: CIImage?
  private let segmentationRequest: VNGeneratePersonSegmentationRequest = {
    let req = VNGeneratePersonSegmentationRequest()
    req.qualityLevel = .balanced
    req.outputPixelFormat = kCVPixelFormatType_OneComponent8
    return req
  }()

  /// A pixel-buffer pool plus the geometry it was created for, so a size change rebuilds it.
  private struct SizedPool {
    let pool: CVPixelBufferPool
    let width: Int
    let height: Int
    let pixelFormat: OSType
  }

  // Reusable IOSurface output pools (NV12 & BGRA for zero-alloc 60fps MetalFX / VT Super-Res)
  private var poolNv12Output: SizedPool?
  private var poolNv12Intermediate: SizedPool?
  private var poolBgraScalerIn: SizedPool?
  private var poolBgraScalerOut: SizedPool?
  private var spatialScaler4k: MTLFXSpatialScaler?
  private var scalerInputWidth: Int = 0
  private var scalerInputHeight: Int = 0

  // Tier-1 macOS 26+ VTLowLatencySuperResolutionScaler state (warmed off the render thread)
  private let vtWarmupQueue = DispatchQueue(
    label: "com.tekskillz.lensbridge.vtsuperres.warmup",
    qos: .utility
  )
  private var vtSuperResBox: AnyObject?
  private var vtSuperResWidth: Int = 0
  private var vtSuperResHeight: Int = 0
  private var vtSuperResOutPool: SizedPool?
  private var vtSuperResWarming: Bool = false

  init() {
    let dev = MTLCreateSystemDefaultDevice()
    self.metalDevice = dev
    self.commandQueue = dev?.makeCommandQueue()
    if let dev {
      self.ciContext = CIContext(
        mtlDevice: dev,
        options: [
          .workingColorSpace: CGColorSpace(name: CGColorSpace.itur_709) as Any,
          .cacheIntermediates: false,
        ]
      )
      var cache: CVMetalTextureCache?
      CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
      self.textureCache = cache
    } else {
      self.ciContext = CIContext()
    }
  }

  func updateEffects(_ next: MacContinuityEffectsState) {
    stateLock.lock()
    effects = next
    stateLock.unlock()
  }

  func currentEffects() -> MacContinuityEffectsState {
    stateLock.lock()
    defer { stateLock.unlock() }
    return effects
  }

  /// Sets the output resolution to the format the consuming app (Zoom, Meet, FaceTime...)
  /// selected, e.g. `1280x720`. Frames of any other size are scaled to it.
  func setOutputDimensions(width: Int, height: Int) {
    guard width >= 160, height >= 90 else { return }
    stateLock.lock()
    outputWidth = width
    outputHeight = height
    stateLock.unlock()
  }

  private func currentOutputDimensions() -> (Int, Int) {
    stateLock.lock()
    defer { stateLock.unlock() }
    return (outputWidth, outputHeight)
  }

  /// Processes an `IOSurface`-backed `CVPixelBuffer`. When zero effects and zero rotation are
  /// active, returns `inputBuffer` directly (true zero-overhead fast path!).
  func processFrame(
    _ inputBuffer: CVPixelBuffer,
    rotationQuadrant: UInt8,
    wireMirror: Bool
  ) -> CVPixelBuffer {
    let fx = currentEffects()
    let (outW, outH) = currentOutputDimensions()
    let shouldMirror = fx.mirrorHorizontal || wireMirror
    let matchesOutputSize =
      CVPixelBufferGetWidth(inputBuffer) == outW && CVPixelBufferGetHeight(inputBuffer) == outH
    if !fx.hasAnyActiveEffect && rotationQuadrant == 0 && !shouldMirror && matchesOutputSize {
      return inputBuffer
    }

    frameLock.lock()
    defer { frameLock.unlock() }
    frameCounter &+= 1
    let workingInput: CVPixelBuffer =
      fx.superResolution4k
      ? (upscaleLowLatencySub1080pIfAvailable(inputBuffer) ?? inputBuffer)
      : inputBuffer
    var image = CIImage(cvPixelBuffer: workingInput)

    // 1. Apply 90-degree sensor rotation & horizontal mirror if requested.
    switch rotationQuadrant & 0x03 {
    case 1:
      image = image.oriented(.right)
    case 2:
      image = image.oriented(.down)
    case 3:
      image = image.oriented(.left)
    default:
      break
    }
    if shouldMirror {
      image = image.oriented(.upMirrored)
    }

    let extent = image.extent
    guard extent.width > 16 && extent.height > 16 else { return inputBuffer }

    // 2. Desk View homography warp (0.5x Ultra-Wide trapezoid -> top-down desk rectangle).
    if fx.deskView {
      image = applyDeskViewWarp(image, tiltDeg: fx.deskViewTiltDeg)
    }

    // 3. Center Stage 15 Hz Vision face tracking + smooth spring framing.
    if fx.centerStage {
      if frameCounter % 4 == 1 {
        // Detect on the oriented (and desk-warped) image so the normalized face boxes share
        // the coordinate space of the crop below.
        updateFaceTrackingTarget(on: image)
      }
      stepSpringCrop()
      let e = image.extent
      let cropRect = CGRect(
        x: e.origin.x + currentCropNormalized.origin.x * e.width,
        y: e.origin.y + currentCropNormalized.origin.y * e.height,
        width: max(64.0, currentCropNormalized.width * e.width),
        height: max(36.0, currentCropNormalized.height * e.height)
      ).intersection(e)
      if !cropRect.isNull && cropRect.width >= 64 && cropRect.height >= 36 {
        let sx = e.width / cropRect.width
        let sy = e.height / cropRect.height
        image = image
          .cropped(to: cropRect)
          .transformed(by: CGAffineTransform(translationX: -cropRect.minX, y: -cropRect.minY))
          .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
      }
    }

    // 4. Portrait Bokeh & Studio Light via Apple Neural Engine person segmentation.
    if fx.portraitBokeh || fx.studioLight {
      if frameCounter % 2 == 1 || latestPersonMaskImage == nil {
        // Segment the image as it will be composited (rotated, mirrored, warped, cropped);
        // a mask from the raw decoder buffer would be misaligned whenever any of those apply.
        updatePersonSegmentationMask(on: image)
      }
      if let rawMask = latestPersonMaskImage {
        let e = image.extent
        let scaledMask = rawMask.transformed(
          by: CGAffineTransform(
            scaleX: e.width / max(1.0, rawMask.extent.width),
            y: e.height / max(1.0, rawMask.extent.height)
          )
        )

        var background = image
        if fx.portraitBokeh {
          let blurRadius = 4.0 + fx.portraitBlurStrength * 18.0
          background = background
            .clampedToExtent()
            .applyingGaussianBlur(sigma: blurRadius)
            .cropped(to: e)
        }
        if fx.studioLight {
          let darkenEV = -0.35 - (fx.studioLightIntensity * 0.65)
          let bgFilter = CIFilter.exposureAdjust()
          bgFilter.inputImage = background
          bgFilter.ev = Float(darkenEV)
          background = bgFilter.outputImage ?? background

          let fgLift = CIFilter.colorControls()
          fgLift.inputImage = image
          fgLift.brightness = Float(0.03 * fx.studioLightIntensity)
          fgLift.contrast = Float(1.0 + 0.08 * fx.studioLightIntensity)
          image = fgLift.outputImage ?? image
        }

        let blend = CIFilter.blendWithMask()
        blend.inputImage = image
        blend.backgroundImage = background
        blend.maskImage = scaledMask
        if let composited = blend.outputImage?.cropped(to: e) {
          image = composited
        }
      }
    }

    // 5. Render at the consumer's resolution. For large outputs (e.g. 4K) with super-resolution
    // on, render at half size and let MetalFX upscale instead of letting CoreImage stretch.
    if fx.superResolution4k && outW >= 2560,
       let intermediate = renderCoreImage(
         image, width: outW / 2, height: outH / 2, slot: &poolNv12Intermediate),
       let upscaled = upscaleWithMetalFX(intermediate, outWidth: outW, outHeight: outH)
    {
      return upscaled
    }

    return renderCoreImage(image, width: outW, height: outH, slot: &poolNv12Output) ?? inputBuffer
  }

  private func applyDeskViewWarp(_ input: CIImage, tiltDeg: Double) -> CIImage {
    let e = input.extent
    let clampedTilt = max(10.0, min(45.0, tiltDeg))
    let insetFraction = CGFloat((clampedTilt - 10.0) / 110.0) // 0.0 .. ~0.32 trapezoid perspective
    // Extract lower ultra-wide desk region and perspective-rectify trapezoid into 16:9 frame.
    let topY = e.minY + e.height * 0.46
    let bottomY = e.minY + e.height * 0.06
    let perspective = CIFilter.perspectiveCorrection()
    perspective.inputImage = input
    perspective.topLeft = CGPoint(x: e.minX + e.width * (0.12 + insetFraction), y: topY)
    perspective.topRight = CGPoint(x: e.maxX - e.width * (0.12 + insetFraction), y: topY)
    perspective.bottomLeft = CGPoint(x: e.minX + e.width * 0.04, y: bottomY)
    perspective.bottomRight = CGPoint(x: e.maxX - e.width * 0.04, y: bottomY)

    guard let warped = perspective.outputImage else { return input }
    let we = warped.extent
    guard we.width > 16 && we.height > 16 else { return input }
    return warped
      .transformed(by: CGAffineTransform(translationX: -we.minX, y: -we.minY))
      .transformed(by: CGAffineTransform(scaleX: e.width / we.width, y: e.height / we.height))
  }

  private func updateFaceTrackingTarget(on image: CIImage) {
    let req = VNDetectFaceRectanglesRequest()
    let handler = VNImageRequestHandler(ciImage: image, options: [.ciContext: ciContext])
    try? handler.perform([req])
    guard let faces = req.results, !faces.isEmpty else {
      targetCropNormalized = CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0)
      return
    }

    var unionBox = faces[0].boundingBox
    for face in faces.dropFirst() {
      unionBox = unionBox.union(face.boundingBox)
    }

    // Pad generously around detected face(s) while preserving 16:9 aspect ratio.
    let targetScale = max(0.52, min(1.0, max(unionBox.width * 2.6, unionBox.height * 2.8)))
    let cx = unionBox.midX
    let cy = unionBox.midY
    let ox = max(0.0, min(1.0 - targetScale, cx - targetScale * 0.5))
    let oy = max(0.0, min(1.0 - targetScale, cy - targetScale * 0.5))
    targetCropNormalized = CGRect(x: ox, y: oy, width: targetScale, height: targetScale)
  }

  private func stepSpringCrop() {
    let alpha: CGFloat = 0.14 // Smooth critically damped frame-to-frame interpolation
    currentCropNormalized.origin.x +=
      (targetCropNormalized.origin.x - currentCropNormalized.origin.x) * alpha
    currentCropNormalized.origin.y +=
      (targetCropNormalized.origin.y - currentCropNormalized.origin.y) * alpha
    currentCropNormalized.size.width +=
      (targetCropNormalized.size.width - currentCropNormalized.size.width) * alpha
    currentCropNormalized.size.height +=
      (targetCropNormalized.size.height - currentCropNormalized.size.height) * alpha
  }

  private func updatePersonSegmentationMask(on image: CIImage) {
    let handler = VNImageRequestHandler(ciImage: image, options: [.ciContext: ciContext])
    try? handler.perform([segmentationRequest])
    if let obs = segmentationRequest.results?.first {
      latestPersonMaskImage = CIImage(cvPixelBuffer: obs.pixelBuffer)
    }
  }

  private func renderCoreImage(
    _ image: CIImage,
    width: Int,
    height: Int,
    slot: inout SizedPool?
  ) -> CVPixelBuffer? {
    guard let pool = ensurePool(&slot, width: width, height: height) else { return nil }
    var outBuffer: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outBuffer) == kCVReturnSuccess,
          let outBuffer
    else {
      return nil
    }

    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    let fitted = Self.aspectPreservingFit(image, into: bounds)

    ciContext.render(
      fitted,
      to: outBuffer,
      bounds: bounds,
      colorSpace: CGColorSpace(name: CGColorSpace.itur_709)
    )
    return outBuffer
  }

  /// Scales `image` uniformly into `bounds` (origin `0,0`), never stretching it.
  ///
  /// Same orientation (e.g. 4:3 or 16:9 into 16:9): center-crop to fill. Portrait into
  /// landscape or the reverse: fit with black bars, so a phone held upright still shows the
  /// whole subject instead of a sliver of it.
  static func aspectPreservingFit(_ image: CIImage, into bounds: CGRect) -> CIImage {
    let e = image.extent
    guard e.width >= 1, e.height >= 1 else { return image }
    let sx = bounds.width / e.width
    let sy = bounds.height / e.height
    let sameOrientation = (e.width >= e.height) == (bounds.width >= bounds.height)
    let scale = sameOrientation ? max(sx, sy) : min(sx, sy)
    let tx = (bounds.width - e.width * scale) / 2
    let ty = (bounds.height - e.height * scale) / 2
    let placed = image
      .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
      .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
      .transformed(by: CGAffineTransform(translationX: tx, y: ty))
    if sameOrientation {
      return placed.cropped(to: bounds)
    }
    let black = CIImage(color: CIColor.black).cropped(to: bounds)
    return placed.composited(over: black)
  }

  /// Hardware Apple Silicon `MetalFX` (`MTLFXSpatialScaler`) 1080p -> 4K spatial super-resolution.
  private func upscaleWithMetalFX(
    _ input1080p: CVPixelBuffer,
    outWidth: Int,
    outHeight: Int
  ) -> CVPixelBuffer? {
    guard let metalDevice, let commandQueue, let textureCache else { return nil }
    let inW = CVPixelBufferGetWidth(input1080p)
    let inH = CVPixelBufferGetHeight(input1080p)

    // MetalFX spatial scaler operates on BGRA8Unorm Metal textures; render/wrap via MetalFX if supported.
    guard MTLFXSpatialScalerDescriptor.supportsDevice(metalDevice) else {
      return nil
    }

    if spatialScaler4k == nil || scalerInputWidth != inW || scalerInputHeight != inH {
      let desc = MTLFXSpatialScalerDescriptor()
      desc.inputWidth = inW
      desc.inputHeight = inH
      desc.outputWidth = outWidth
      desc.outputHeight = outHeight
      desc.colorTextureFormat = .bgra8Unorm
      desc.outputTextureFormat = .bgra8Unorm
      desc.colorProcessingMode = .perceptual
      spatialScaler4k = desc.makeSpatialScaler(device: metalDevice)
      scalerInputWidth = inW
      scalerInputHeight = inH
    }
    guard let scaler = spatialScaler4k else { return nil }

    guard
      let inPool = ensurePool(
        &poolBgraScalerIn,
        width: inW,
        height: inH,
        pixelFormat: kCVPixelFormatType_32BGRA
      ),
      let outPool = ensurePool(
        &poolBgraScalerOut,
        width: outWidth,
        height: outHeight,
        pixelFormat: kCVPixelFormatType_32BGRA
      )
    else {
      return nil
    }
    var inBgra: CVPixelBuffer?
    var outBgra: CVPixelBuffer?
    guard
      CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, inPool, &inBgra) == kCVReturnSuccess,
      CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, outPool, &outBgra) == kCVReturnSuccess,
      let inBgra, let outBgra
    else {
      return nil
    }

    ciContext.render(CIImage(cvPixelBuffer: input1080p), to: inBgra)

    var inCvTex: CVMetalTexture?
    var outCvTex: CVMetalTexture?
    guard
      CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, inBgra, nil, .bgra8Unorm, inW, inH, 0, &inCvTex) == kCVReturnSuccess,
      CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, outBgra, nil, .bgra8Unorm, outWidth, outHeight, 0, &outCvTex) == kCVReturnSuccess,
      let inCvTex, let outCvTex,
      let inMtlTex = CVMetalTextureGetTexture(inCvTex),
      let outMtlTex = CVMetalTextureGetTexture(outCvTex),
      let cmdBuf = commandQueue.makeCommandBuffer()
    else {
      return nil
    }

    scaler.colorTexture = inMtlTex
    scaler.outputTexture = outMtlTex
    scaler.encode(commandBuffer: cmdBuf)
    cmdBuf.commit()
    cmdBuf.waitUntilCompleted()

    return renderCoreImage(
      CIImage(cvPixelBuffer: outBgra), width: outWidth, height: outHeight, slot: &poolNv12Output)
  }

  /// Tier-1 macOS 26+ `VTLowLatencySuperResolutionScalerConfiguration` (`540p/720p -> 1080p/1440p`)
  /// warmed asynchronously on `vtWarmupQueue` so ML model loading never stalls real-time video.
  private func upscaleLowLatencySub1080pIfAvailable(_ inputBuffer: CVPixelBuffer) -> CVPixelBuffer? {
    guard #available(macOS 26.0, *) else { return nil }
    guard VTLowLatencySuperResolutionScalerConfiguration.isSupported, let commandQueue else {
      return nil
    }
    let inW = CVPixelBufferGetWidth(inputBuffer)
    let inH = CVPixelBufferGetHeight(inputBuffer)
    guard inW >= 320, inH >= 240, inW <= 1280, inH <= 720 else {
      return nil
    }

    stateLock.lock()
    let readyProcessor =
      (vtSuperResWidth == inW && vtSuperResHeight == inH)
      ? (vtSuperResBox as? VTFrameProcessor)
      : nil
    let readyOutPool = vtSuperResOutPool
    let shouldWarm = (readyProcessor == nil && !vtSuperResWarming)
    if shouldWarm {
      vtSuperResWarming = true
    }
    stateLock.unlock()

    if shouldWarm {
      vtWarmupQueue.async { [weak self] in
        guard let self else { return }
        let factors = VTLowLatencySuperResolutionScalerConfiguration.__supportedScaleFactors(
          forFrameWidth: inW,
          frameHeight: inH
        )
        let chosenScale: Float =
          factors.contains(where: { abs($0.floatValue - 2.0) < 0.05 })
          ? 2.0
          : (factors.first?.floatValue ?? 0.0)
        guard chosenScale >= 1.25 else {
          self.stateLock.lock()
          self.vtSuperResWarming = false
          self.stateLock.unlock()
          return
        }
        let cfg = VTLowLatencySuperResolutionScalerConfiguration(
          frameWidth: inW,
          frameHeight: inH,
          scaleFactor: chosenScale
        )
        let proc = VTFrameProcessor()
        do {
          try proc.startSession(configuration: cfg)
          let outW = Int(round(Float(inW) * chosenScale))
          let outH = Int(round(Float(inH) * chosenScale))
          var pool: SizedPool?
          _ = self.ensurePool(&pool, width: outW, height: outH)
          self.stateLock.lock()
          self.vtSuperResBox = proc
          self.vtSuperResWidth = inW
          self.vtSuperResHeight = inH
          self.vtSuperResOutPool = pool
          self.vtSuperResWarming = false
          self.stateLock.unlock()
        } catch {
          self.stateLock.lock()
          self.vtSuperResWarming = false
          self.stateLock.unlock()
        }
      }
      return nil
    }

    guard let processor = readyProcessor, let outPool = readyOutPool?.pool else {
      return nil
    }
    var dstBuffer: CVPixelBuffer?
    guard
      CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, outPool, &dstBuffer) == kCVReturnSuccess,
      let dstBuffer
    else {
      return nil
    }
    let pts = CMTime(value: CMTimeValue(frameCounter), timescale: 60)
    guard
      let srcFrame = VTFrameProcessorFrame(buffer: inputBuffer, presentationTimeStamp: pts),
      let dstFrame = VTFrameProcessorFrame(buffer: dstBuffer, presentationTimeStamp: pts),
      let cmdBuf = commandQueue.makeCommandBuffer()
    else {
      return nil
    }
    let params = VTLowLatencySuperResolutionScalerParameters(
      sourceFrame: srcFrame,
      destinationFrame: dstFrame
    )
    processor.process(with: cmdBuf, parameters: params)
    cmdBuf.commit()
    cmdBuf.waitUntilCompleted()
    return dstBuffer
  }

  private func ensurePool(
    _ slot: inout SizedPool?,
    width: Int,
    height: Int,
    pixelFormat: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
  ) -> CVPixelBufferPool? {
    if let existing = slot, existing.width == width, existing.height == height,
      existing.pixelFormat == pixelFormat
    {
      return existing.pool
    }
    let poolAttrs: [CFString: Any] = [
      kCVPixelBufferPoolMinimumBufferCountKey: 4
    ]
    let bufferAttrs: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: pixelFormat,
      kCVPixelBufferWidthKey: width,
      kCVPixelBufferHeightKey: height,
      kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
      kCVPixelBufferMetalCompatibilityKey: true,
    ]
    var created: CVPixelBufferPool?
    CVPixelBufferPoolCreate(
      kCFAllocatorDefault,
      poolAttrs as CFDictionary,
      bufferAttrs as CFDictionary,
      &created
    )
    slot = created.map {
      SizedPool(pool: $0, width: width, height: height, pixelFormat: pixelFormat)
    }
    return created
  }
}
