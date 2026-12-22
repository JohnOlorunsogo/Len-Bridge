import CoreImage
import CoreMedia
import CoreMediaIO
import CoreVideo
import Darwin
import Foundation
import Metal

/// Remembers every CoreMediaIO property listener it adds so they can be removed again: CMIO keeps
/// a listener (and the connector it captures) alive until it is removed with the same block.
final class CMIOListenerRegistry {
  typealias ListenerCall = (
    CMIOObjectID, CMIOObjectPropertyAddress, DispatchQueue, @escaping CMIOObjectPropertyListenerBlock
  ) -> OSStatus

  private struct Entry {
    let object: CMIOObjectID
    let address: CMIOObjectPropertyAddress
    let block: CMIOObjectPropertyListenerBlock
  }

  private let queue: DispatchQueue
  private let addListener: ListenerCall
  private let removeListener: ListenerCall
  private var entries: [Entry] = []

  init(
    queue: DispatchQueue,
    add: @escaping ListenerCall = { object, address, queue, block in
      var address = address
      return CMIOObjectAddPropertyListenerBlock(object, &address, queue, block)
    },
    remove: @escaping ListenerCall = { object, address, queue, block in
      var address = address
      return CMIOObjectRemovePropertyListenerBlock(object, &address, queue, block)
    }
  ) {
    self.queue = queue
    self.addListener = add
    self.removeListener = remove
  }

  var count: Int { entries.count }

  func add(
    object: CMIOObjectID,
    selector: CMIOObjectPropertySelector,
    block: @escaping CMIOObjectPropertyListenerBlock
  ) {
    let address = CMIOObjectPropertyAddress(
      mSelector: selector,
      mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
      mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
    )
    if addListener(object, address, queue, block) == kCMIOHardwareNoError {
      entries.append(Entry(object: object, address: address, block: block))
    }
  }

  /// Removes the listeners on `object`, or every listener when `object` is nil.
  func removeAll(on object: CMIOObjectID? = nil) {
    entries.removeAll { entry in
      guard object == nil || entry.object == object else { return false }
      // A device that already vanished reports an error here; the entry is dropped either way.
      _ = removeListener(entry.object, entry.address, queue, entry.block)
      return true
    }
  }
}

/// Connects the unsandboxed Hardened-Runtime Host App to `"LensBridge Camera"`'s sandboxed
/// `CMIOExtension` Sink stream, maintains the AMFI App Group PID + start-time lease
/// (`host_sink_lease.json`), observes `4cc_clnt_glob_0000` / `4cc_fmti_glob_0000` DAL consumer
/// demand, and pushes `CMClockGetHostTimeClock()`-stamped NV12 `IOSurface` `CMSampleBuffer`s.
final class CMIOSinkConnector {
  private static let appGroupId = "A94Y64M4JL.com.tekskillz.lensbridge"
  private static let targetCameraName = "LensBridge Camera"
  // FourCCs matching "4cc_clnt_glob_0000" ('clnt') and "4cc_fmti_glob_0000" ('fmti')
  private static let fourCcClientCount: CMIOObjectPropertySelector = 0x636C_6E74
  private static let fourCcFormatInfo: CMIOObjectPropertySelector = 0x666D_7469

  private let ioQueue = DispatchQueue(label: "com.tekskillz.lensbridge.cmio.connector")
  private let ciContext: CIContext
  private var nv12Pool: CVPixelBufferPool?
  private var nv12PoolWidth: Int = 0
  private var nv12PoolHeight: Int = 0

  private var deviceId: CMIODeviceID = 0
  private var observedDeviceId: CMIODeviceID = 0
  private var observingHardwareDevices = false
  private let listeners: CMIOListenerRegistry
  private var sinkStreamId: CMIOStreamID = 0
  private var sinkQueue: CMSimpleQueue?
  private var sinkStarted = false

  /// Called on the connector's queue with the resolution the consuming app selected on the
  /// virtual camera (from `4cc_fmti_glob_0000`), so frames can be rendered at that size.
  var onConsumerFormatChanged: ((Int, Int) -> Void)?

  init(listeners: CMIOListenerRegistry? = nil) {
    if let dev = MTLCreateSystemDefaultDevice() {
      self.ciContext = CIContext(
        mtlDevice: dev,
        options: [
          .workingColorSpace: CGColorSpace(name: CGColorSpace.itur_709) as Any,
          .cacheIntermediates: false,
        ]
      )
    } else {
      self.ciContext = CIContext()
    }
    self.listeners = listeners ?? CMIOListenerRegistry(queue: ioQueue)
  }

  func start() {
    writeAppGroupHostPidLease()
    ioQueue.async { [weak self] in
      guard let self else { return }
      self.observeHardwareDeviceChangesLocked()
      self.discoverAndAttachSinkStream()
    }
  }

  func stop() {
    ioQueue.sync {
      resetSinkAttachmentLocked()
      // Without this every start/stop cycle left listeners behind that kept firing (and kept
      // this connector alive) for a device the connector no longer used.
      listeners.removeAll()
      observingHardwareDevices = false
      observedDeviceId = 0
      deviceId = 0
    }
  }

  /// Number of CoreMediaIO property listeners currently installed (for tests).
  var installedListenerCount: Int {
    ioQueue.sync { listeners.count }
  }

  /// Enqueues an `IOSurface`-backed `CVPixelBuffer` stamped onto `CMClockGetHostTimeClock()`
  /// into the `CMIOExtension` Sink stream queue. Converts non-NV12 buffers (e.g. `32BGRA`
  /// diagnostic test frames) to `420v` NV12 so the buffer matches `LensBridgeExtensionProvider`.
  func enqueueFrame(_ pixelBuffer: CVPixelBuffer, hostPtsNs: UInt64) {
    ioQueue.async { [weak self] in
      guard let self else { return }
      if !self.sinkStarted || self.sinkStreamId == 0 || self.sinkQueue == nil {
        self.discoverAndAttachSinkStream()
      }
      guard self.sinkStarted, let queue = self.sinkQueue else { return }

      // Never block or overflow if the 2-slot Sink queue is momentarily full.
      let cap = CMSimpleQueueGetCapacity(queue)
      if cap > 0 && CMSimpleQueueGetCount(queue) >= cap {
        return
      }

      let nv12Buffer: CVPixelBuffer
      if CVPixelBufferGetPixelFormatType(pixelBuffer)
        == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
      {
        nv12Buffer = pixelBuffer
      } else if let converted = self.convertToNv12SurfaceLocked(pixelBuffer) {
        nv12Buffer = converted
      } else {
        return
      }

      var formatDesc: CMVideoFormatDescription?
      guard
        CMVideoFormatDescriptionCreateForImageBuffer(
          allocator: kCFAllocatorDefault,
          imageBuffer: nv12Buffer,
          formatDescriptionOut: &formatDesc
        ) == noErr, let formatDesc
      else {
        return
      }

      // CMIOExtension Sink & Source streams use `clockType: .hostTime` (`CMClockGetHostTimeClock`),
      // so always stamp outgoing buffers in the host-time clock domain rather than Rust's
      // process-relative `Instant` epoch.
      let pts = CMClockGetTime(CMClockGetHostTimeClock())

      var timing = CMSampleTimingInfo(
        duration: CMTime(value: 1, timescale: 60),
        presentationTimeStamp: pts,
        decodeTimeStamp: .invalid
      )
      var sampleBuffer: CMSampleBuffer?
      guard
        CMSampleBufferCreateForImageBuffer(
          allocator: kCFAllocatorDefault,
          imageBuffer: nv12Buffer,
          dataReady: true,
          makeDataReadyCallback: nil,
          refcon: nil,
          formatDescription: formatDesc,
          sampleTiming: &timing,
          sampleBufferOut: &sampleBuffer
        ) == noErr, let sampleBuffer
      else {
        return
      }

      // Transfer +1 ownership to CoreMediaIO's Sink CMSimpleQueue; CoreMediaIO releases the
      // sample buffer after consuming it. Only release here if enqueue itself fails.
      let retained = Unmanaged.passRetained(sampleBuffer).toOpaque()
      if CMSimpleQueueEnqueue(queue, element: retained) != noErr {
        Unmanaged<CMSampleBuffer>.fromOpaque(retained).release()
      }
    }
  }

  private func convertToNv12SurfaceLocked(_ src: CVPixelBuffer) -> CVPixelBuffer? {
    let width = CVPixelBufferGetWidth(src)
    let height = CVPixelBufferGetHeight(src)
    guard width > 0 && height > 0 else { return nil }

    if nv12Pool == nil || nv12PoolWidth != width || nv12PoolHeight != height {
      let poolAttrs: [CFString: Any] = [
        kCVPixelBufferPoolMinimumBufferCountKey: 3
      ]
      let bufferAttrs: [CFString: Any] = [
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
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
        nv12Pool = created
        nv12PoolWidth = width
        nv12PoolHeight = height
      }
    }

    guard let pool = nv12Pool else { return nil }
    var dst: CVPixelBuffer?
    guard
      CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dst) == kCVReturnSuccess,
      let dst
    else {
      return nil
    }

    ciContext.render(
      CIImage(cvPixelBuffer: src),
      to: dst,
      bounds: CGRect(x: 0, y: 0, width: width, height: height),
      colorSpace: CGColorSpace(name: CGColorSpace.itur_709)
    )
    return dst
  }

  private func resetSinkAttachmentLocked() {
    if sinkStarted && deviceId != 0 && sinkStreamId != 0 {
      CMIODeviceStopStream(deviceId, sinkStreamId)
    }
    sinkStarted = false
    sinkQueue = nil
    sinkStreamId = 0
  }

  private func observeHardwareDeviceChangesLocked() {
    guard !observingHardwareDevices else { return }
    observingHardwareDevices = true
    listeners.add(
      object: CMIOObjectID(kCMIOObjectSystemObject),
      selector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices)
    ) { [weak self] _, _ in
      guard let self else { return }
      let currentDev = self.findLensBridgeDeviceId()
      if currentDev == nil {
        self.resetSinkAttachmentLocked()
        self.stopObservingDemandLocked()
        self.deviceId = 0
        lensbridge_notify_dal_demand(0, 1920, 1080, 60)
      } else if let currentDev, currentDev != self.deviceId || !self.sinkStarted {
        self.resetSinkAttachmentLocked()
        self.attachToCameraDevice(currentDev)
      }
    }
  }

  /// Writes `{ "pid": getpid(), "startTvSec": pbi_start_tvsec }` (`0600`) inside the shared
  /// AMFI-protected Team App Group container so `LensBridgeSinkStream` can authenticate this process.
  private func writeAppGroupHostPidLease() {
    guard
      let containerUrl = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: Self.appGroupId
      )
    else {
      return
    }
    let pid = getpid()
    var bsdInfo = proc_bsdinfo()
    let stride = Int32(MemoryLayout<proc_bsdinfo>.stride)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, stride) == stride else {
      return
    }

    let payload: [String: Any] = [
      "pid": pid,
      "startTvSec": bsdInfo.pbi_start_tvsec,
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: payload) else {
      return
    }
    let leaseUrl = containerUrl.appendingPathComponent("host_sink_lease.json")
    try? data.write(to: leaseUrl, options: .atomic)
    try? FileManager.default.setAttributes(
      [.posixPermissions: 0o600],
      ofItemAtPath: leaseUrl.path
    )
  }

  /// Returns `true` if `"LensBridge Camera"` is currently registered and visible in CoreMediaIO
  /// (i.e. Zoom, FaceTime, Google Meet, and QuickTime can select it).
  func isCameraDeviceRegistered() -> Bool {
    findLensBridgeDeviceId() != nil
  }

  private func findLensBridgeDeviceId() -> CMIODeviceID? {
    var propAddr = CMIOObjectPropertyAddress(
      mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
      mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
      mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
    )
    var dataSize: UInt32 = 0
    guard
      CMIOObjectGetPropertyDataSize(
        CMIOObjectID(kCMIOObjectSystemObject),
        &propAddr,
        0,
        nil,
        &dataSize
      ) == kCMIOHardwareNoError, dataSize >= MemoryLayout<CMIODeviceID>.size
    else {
      return nil
    }

    let count = Int(dataSize) / MemoryLayout<CMIODeviceID>.size
    var devices = [CMIODeviceID](repeating: 0, count: count)
    var dataUsed: UInt32 = 0
    guard
      CMIOObjectGetPropertyData(
        CMIOObjectID(kCMIOObjectSystemObject),
        &propAddr,
        0,
        nil,
        dataSize,
        &dataUsed,
        &devices
      ) == kCMIOHardwareNoError
    else {
      return nil
    }

    for dev in devices {
      if copyStringProperty(
        objectId: dev,
        selector: CMIOObjectPropertySelector(kCMIOObjectPropertyName)
      ) == Self.targetCameraName {
        return dev
      }
    }
    return nil
  }

  private func discoverAndAttachSinkStream() {
    if let dev = findLensBridgeDeviceId() {
      attachToCameraDevice(dev)
    }
  }

  private func attachToCameraDevice(_ dev: CMIODeviceID) {
    self.deviceId = dev
    if observedDeviceId != dev {
      // The extension re-registered under a new device id: drop the old device's listeners
      // before adding them on the new one.
      stopObservingDemandLocked()
      observedDeviceId = dev
      observeDemandProperties(on: dev)
    }
    pollAndForwardDemandProperties(on: dev)

    // In CoreMediaIO (host-centric naming), CMIOExtensionStreamDirection.sink maps to
    // kCMIODevicePropertyScopeOutput (kCMIOStreamPropertyDirection == 0), while the public
    // .source capture stream read by Zoom/FaceTime is kCMIODevicePropertyScopeInput (direction == 1).
    guard let sinkId = findSinkStreamId(on: dev) else {
      NSLog("LensBridge CMIOSinkConnector: could not locate Sink stream on device \(dev)")
      return
    }

    // CoreMediaIO requires a non-NULL queueAlteredProc to return a non-nil CMSimpleQueue for a
    // Sink stream, and CoreMediaIO itself releases each consumed CMSampleBuffer after XPC send.
    // Do NOT call Unmanaged<CMSampleBuffer>.fromOpaque(token).release() here (double-release crash).
    var queueUnmanaged: Unmanaged<CMSimpleQueue>?
    let copyStatus = CMIOStreamCopyBufferQueue(
      sinkId,
      { _, _, _ in },
      nil,
      &queueUnmanaged
    )
    guard copyStatus == kCMIOHardwareNoError, let queue = queueUnmanaged?.takeRetainedValue() else {
      NSLog("LensBridge CMIOSinkConnector: CMIOStreamCopyBufferQueue failed (\(copyStatus))")
      return
    }

    let startStatus = CMIODeviceStartStream(dev, sinkId)
    guard startStatus == kCMIOHardwareNoError else {
      NSLog("LensBridge CMIOSinkConnector: CMIODeviceStartStream failed (\(startStatus))")
      return
    }

    self.sinkStreamId = sinkId
    self.sinkQueue = queue
    self.sinkStarted = true
  }

  private func findSinkStreamId(on dev: CMIODeviceID) -> CMIOStreamID? {
    let scopes: [CMIOObjectPropertyScope] = [
      CMIOObjectPropertyScope(kCMIODevicePropertyScopeOutput),
      CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
    ]
    for scope in scopes {
      var streamsAddr = CMIOObjectPropertyAddress(
        mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyStreams),
        mScope: scope,
        mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
      )
      var size: UInt32 = 0
      guard
        CMIOObjectGetPropertyDataSize(dev, &streamsAddr, 0, nil, &size) == kCMIOHardwareNoError,
        size >= MemoryLayout<CMIOStreamID>.size
      else {
        continue
      }
      let count = Int(size) / MemoryLayout<CMIOStreamID>.size
      var streams = [CMIOStreamID](repeating: 0, count: count)
      var used: UInt32 = 0
      guard
        CMIOObjectGetPropertyData(dev, &streamsAddr, 0, nil, size, &used, &streams)
          == kCMIOHardwareNoError
      else {
        continue
      }
      if scope == CMIOObjectPropertyScope(kCMIODevicePropertyScopeOutput), let first = streams.first
      {
        return first
      }
      for streamId in streams {
        var dirAddr = CMIOObjectPropertyAddress(
          mSelector: CMIOObjectPropertySelector(kCMIOStreamPropertyDirection),
          mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
          mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var direction: UInt32 = 1
        var dirUsed: UInt32 = 0
        let dirSize = UInt32(MemoryLayout<UInt32>.size)
        // kCMIOStreamPropertyDirection: 0 = output (CMIOExtension .sink), 1 = input (.source).
        if CMIOObjectGetPropertyData(streamId, &dirAddr, 0, nil, dirSize, &dirUsed, &direction)
          == kCMIOHardwareNoError && direction == 0
        {
          return streamId
        }
      }
    }
    return nil
  }

  private func observeDemandProperties(on dev: CMIODeviceID) {
    for sel in [Self.fourCcClientCount, Self.fourCcFormatInfo] {
      listeners.add(object: dev, selector: sel) { [weak self] _, _ in
        self?.pollAndForwardDemandProperties(on: dev)
      }
    }
  }

  private func stopObservingDemandLocked() {
    if observedDeviceId != 0 {
      listeners.removeAll(on: observedDeviceId)
    }
    observedDeviceId = 0
  }

  private func pollAndForwardDemandProperties(on dev: CMIODeviceID) {
    let clientStr = copyStringProperty(objectId: dev, selector: Self.fourCcClientCount) ?? "0"
    let fmtStr = copyStringProperty(objectId: dev, selector: Self.fourCcFormatInfo) ?? "1920x1080@60"

    let clients = UInt32(clientStr) ?? 0
    var width: UInt32 = 1920
    var height: UInt32 = 1080
    var fps: UInt32 = 60

    let parts = fmtStr.split(separator: "@")
    if parts.count == 2 {
      fps = UInt32(parts[1]) ?? 60
      let dims = parts[0].split(separator: "x")
      if dims.count == 2 {
        width = UInt32(dims[0]) ?? 1920
        height = UInt32(dims[1]) ?? 1080
      }
    }

    lensbridge_notify_dal_demand(clients, width, height, fps)
    onConsumerFormatChanged?(Int(width), Int(height))
  }

  private func copyStringProperty(
    objectId: CMIOObjectID,
    selector: CMIOObjectPropertySelector
  ) -> String? {
    var addr = CMIOObjectPropertyAddress(
      mSelector: selector,
      mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
      mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
    )
    guard CMIOObjectHasProperty(objectId, &addr) else { return nil }
    var cfStr: CFString?
    let size = UInt32(MemoryLayout<CFString?>.size)
    var used: UInt32 = 0
    let status = withUnsafeMutablePointer(to: &cfStr) { ptr in
      CMIOObjectGetPropertyData(objectId, &addr, 0, nil, size, &used, ptr)
    }
    guard status == kCMIOHardwareNoError, let cfStr else { return nil }
    return cfStr as String
  }
}
