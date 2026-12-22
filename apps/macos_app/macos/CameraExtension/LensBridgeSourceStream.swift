import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation

/// Public `CMIOExtensionStreamDirection.source` stream read by Zoom, FaceTime, Google Meet, and OBS.
/// Emits a zero-copy 30fps `IOSurface` standby slate immediately on `startStream()` until live
/// Sink frames arrive from the Host App so WebRTC/Zoom never time out while the phone wakes.
final class LensBridgeSourceStreamSource: NSObject, CMIOExtensionStreamSource {
  private(set) var stream: CMIOExtensionStream!
  let formats: [CMIOExtensionStreamFormat]
  private weak var deviceSource: LensBridgeDeviceSource?

  // All mutable state below is only touched on `queue`; the standby timer runs on it too.
  private let queue = DispatchQueue(label: "com.tekskillz.lensbridge.cmio.source")
  private var activeFormatIndex: Int = 0
  private var streamingClients: Int = 0
  private var sequenceNumber: UInt64 = 0
  private var lastLiveFrameHostNs: UInt64 = 0
  private var standbyTimer: DispatchSourceTimer?
  private var cachedStandbyBuffer: CVPixelBuffer?

  init(
    localizedName: String,
    streamID: UUID,
    formats: [CMIOExtensionStreamFormat],
    deviceSource: LensBridgeDeviceSource
  ) {
    self.formats = formats
    self.deviceSource = deviceSource
    super.init()
    stream = CMIOExtensionStream(
      localizedName: localizedName,
      streamID: streamID,
      direction: .source,
      clockType: .hostTime,
      source: self
    )
  }

  var availableProperties: Set<CMIOExtensionProperty> {
    [.streamActiveFormatIndex, .streamFrameDuration]
  }

  func streamProperties(
    forProperties properties: Set<CMIOExtensionProperty>
  ) throws -> CMIOExtensionStreamProperties {
    let props = CMIOExtensionStreamProperties(dictionary: [:])
    let formatIndex = queue.sync { activeFormatIndex }
    if properties.contains(.streamActiveFormatIndex) {
      props.activeFormatIndex = formatIndex
    }
    if properties.contains(.streamFrameDuration) {
      props.frameDuration = formats[formatIndex].minFrameDuration
    }
    return props
  }

  func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
    if let idx = streamProperties.activeFormatIndex, idx >= 0 && idx < formats.count {
      // The standby timer reads both fields on `queue`; changing them here without it could
      // hand the consumer a slate of the old size.
      let summary: String = queue.sync {
        activeFormatIndex = idx
        cachedStandbyBuffer = nil
        return currentFormatSummaryLocked()
      }
      deviceSource?.updateConsumerDemand(delta: 0, formatSummary: summary)
    }
  }

  func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
    true
  }

  func startStream() throws {
    let summary: String = queue.sync {
      streamingClients += 1
      if streamingClients == 1 {
        startStandbySlateTimerLocked()
      }
      return currentFormatSummaryLocked()
    }
    deviceSource?.updateConsumerDemand(delta: 1, formatSummary: summary)
  }

  func stopStream() throws {
    let summary: String = queue.sync {
      streamingClients = max(0, streamingClients - 1)
      if streamingClients == 0 {
        standbyTimer?.cancel()
        standbyTimer = nil
      }
      return currentFormatSummaryLocked()
    }
    deviceSource?.updateConsumerDemand(delta: -1, formatSummary: summary)
  }

  func enqueueLiveSampleBuffer(_ sampleBuffer: CMSampleBuffer, hostTimeNs: UInt64) {
    queue.async { [weak self] in
      guard let self, self.streamingClients > 0 else { return }
      self.lastLiveFrameHostNs = hostTimeNs
      self.sequenceNumber &+= 1
      self.stream.send(
        sampleBuffer,
        discontinuity: [],
        hostTimeInNanoseconds: hostTimeNs
      )
    }
  }

  private func currentFormatSummaryLocked() -> String {
    let fmt = formats[activeFormatIndex]
    let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
    let fps = max(1, Int(round(Double(fmt.minFrameDuration.timescale) / Double(max(1, fmt.minFrameDuration.value)))))
    return "\(dims.width)x\(dims.height)@\(fps)"
  }

  private func startStandbySlateTimerLocked() {
    standbyTimer?.cancel()
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now(), repeating: .milliseconds(33))
    timer.setEventHandler { [weak self] in
      guard let self, self.streamingClients > 0 else { return }
      let nowNs = DispatchTime.now().uptimeNanoseconds
      // Suppress standby slate whenever live Sink frames arrived within the last 1.2 seconds.
      if self.lastLiveFrameHostNs > 0 && nowNs > self.lastLiveFrameHostNs
        && (nowNs - self.lastLiveFrameHostNs) < 1_200_000_000
      {
        return
      }
      if let slate = self.makeOrReuseStandbySampleBuffer(hostTimeNs: nowNs) {
        self.sequenceNumber &+= 1
        self.stream.send(slate, discontinuity: [], hostTimeInNanoseconds: nowNs)
      }
    }
    standbyTimer = timer
    timer.resume()
  }

  private func makeOrReuseStandbySampleBuffer(hostTimeNs: UInt64) -> CMSampleBuffer? {
    let fmt = formats[activeFormatIndex]
    let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)

    if cachedStandbyBuffer == nil {
      let attrs: [CFString: Any] = [
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        kCVPixelBufferWidthKey: Int(dims.width),
        kCVPixelBufferHeightKey: Int(dims.height),
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      ]
      var pb: CVPixelBuffer?
      if CVPixelBufferCreate(
        kCFAllocatorDefault,
        Int(dims.width),
        Int(dims.height),
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        attrs as CFDictionary,
        &pb
      ) == kCVReturnSuccess, let pb {
        fillStandbyStudioGradientNV12(pb)
        cachedStandbyBuffer = pb
      }
    }

    guard let pixelBuffer = cachedStandbyBuffer else { return nil }
    var formatDesc: CMVideoFormatDescription?
    guard CMVideoFormatDescriptionCreateForImageBuffer(
      allocator: kCFAllocatorDefault,
      imageBuffer: pixelBuffer,
      formatDescriptionOut: &formatDesc
    ) == noErr, let formatDesc else {
      return nil
    }

    var timing = CMSampleTimingInfo(
      duration: CMTime(value: 1, timescale: 30),
      presentationTimeStamp: CMClockMakeHostTimeFromSystemUnits(mach_absolute_time()),
      decodeTimeStamp: .invalid
    )
    var sampleBuffer: CMSampleBuffer?
    CMSampleBufferCreateForImageBuffer(
      allocator: kCFAllocatorDefault,
      imageBuffer: pixelBuffer,
      dataReady: true,
      makeDataReadyCallback: nil,
      refcon: nil,
      formatDescription: formatDesc,
      sampleTiming: &timing,
      sampleBufferOut: &sampleBuffer
    )
    return sampleBuffer
  }

  private func fillStandbyStudioGradientNV12(_ pixelBuffer: CVPixelBuffer) {
    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

    let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
    let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
    if let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) {
      let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
      let ptr = yBase.assumingMemoryBound(to: UInt8.self)
      for row in 0..<height {
        // Subtle dark charcoal studio slate (video-range Y = 22..36)
        let luma = UInt8(22 + (row * 14) / max(1, height))
        memset(ptr.advanced(by: row * yStride), Int32(luma), width)
      }
    }
    if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) {
      let uvHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
      let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
      // Neutral studio blue-slate tint (Cb = 132, Cr = 126)
      let ptr = uvBase.assumingMemoryBound(to: UInt8.self)
      for row in 0..<uvHeight {
        let rowPtr = ptr.advanced(by: row * uvStride)
        var col = 0
        while col + 1 < uvStride {
          rowPtr[col] = 132
          rowPtr[col + 1] = 126
          col += 2
        }
      }
    }
  }
}
