import CoreMedia
import CoreMediaIO
import CoreVideo
import Darwin
import Foundation

/// Connects the unsandboxed Hardened-Runtime Host App to `"LensBridge Camera"`'s sandboxed
/// `CMIOExtension` Sink stream, maintains the AMFI App Group PID + start-time lease
/// (`host_sink_lease.json`), observes `4cc_clnt_glob_0000` / `4cc_fmti_glob_0000` DAL consumer
/// demand, and pushes `CMClockGetHostTimeClock()`-stamped `IOSurface` `CMSampleBuffer`s.
final class CMIOSinkConnector {
  private static let appGroupId = "A94Y64M4JL.com.tekskillz.lensbridge"
  private static let targetCameraName = "LensBridge Camera"
  // FourCCs matching "4cc_clnt_glob_0000" ('clnt') and "4cc_fmti_glob_0000" ('fmti')
  private static let fourCcClientCount: CMIOObjectPropertySelector = 0x636C_6E74
  private static let fourCcFormatInfo: CMIOObjectPropertySelector = 0x666D_7469

  private let ioQueue = DispatchQueue(label: "com.tekskillz.lensbridge.cmio.connector")
  private var deviceId: CMIODeviceID = 0
  private var sinkStreamId: CMIOStreamID = 0
  private var sinkQueue: CMSimpleQueue?
  private var sinkStarted = false

  func start() {
    writeAppGroupHostPidLease()
    ioQueue.async { [weak self] in
      self?.discoverAndAttachSinkStream()
    }
  }

  func stop() {
    ioQueue.sync {
      if sinkStarted && deviceId != 0 && sinkStreamId != 0 {
        CMIODeviceStopStream(deviceId, sinkStreamId)
      }
      sinkStarted = false
      sinkQueue = nil
    }
  }

  /// Enqueues an `IOSurface`-backed `CVPixelBuffer` stamped onto `CMClockGetHostTimeClock()`
  /// into the `CMIOExtension` Sink stream queue.
  func enqueueFrame(_ pixelBuffer: CVPixelBuffer, hostPtsNs: UInt64) {
    ioQueue.async { [weak self] in
      guard let self else { return }
      if self.sinkStreamId == 0 || self.sinkQueue == nil {
        self.discoverAndAttachSinkStream()
      }
      guard let queue = self.sinkQueue else { return }

      // Never block or overflow if the 2-slot Sink queue is momentarily full.
      let cap = CMSimpleQueueGetCapacity(queue)
      if cap > 0 && CMSimpleQueueGetCount(queue) >= cap {
        return
      }

      var formatDesc: CMVideoFormatDescription?
      guard
        CMVideoFormatDescriptionCreateForImageBuffer(
          allocator: kCFAllocatorDefault,
          imageBuffer: pixelBuffer,
          formatDescriptionOut: &formatDesc
        ) == noErr, let formatDesc
      else {
        return
      }

      let pts =
        hostPtsNs > 0
        ? CMTime(value: CMTimeValue(hostPtsNs), timescale: 1_000_000_000)
        : CMClockGetTime(CMClockGetHostTimeClock())

      var timing = CMSampleTimingInfo(
        duration: CMTime(value: 1, timescale: 60),
        presentationTimeStamp: pts,
        decodeTimeStamp: .invalid
      )
      var sampleBuffer: CMSampleBuffer?
      guard
        CMSampleBufferCreateForImageBuffer(
          allocator: kCFAllocatorDefault,
          imageBuffer: pixelBuffer,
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

      let retained = Unmanaged.passRetained(sampleBuffer).toOpaque()
      if CMSimpleQueueEnqueue(queue, element: retained) != noErr {
        Unmanaged<CMSampleBuffer>.fromOpaque(retained).release()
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

  private func discoverAndAttachSinkStream() {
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
      return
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
      return
    }

    for dev in devices {
      if copyStringProperty(objectId: dev, selector: CMIOObjectPropertySelector(kCMIOObjectPropertyName))
        == Self.targetCameraName
      {
        attachToCameraDevice(dev)
        return
      }
    }
  }

  private func attachToCameraDevice(_ dev: CMIODeviceID) {
    self.deviceId = dev
    observeDemandProperties(on: dev)
    pollAndForwardDemandProperties(on: dev)

    var streamsAddr = CMIOObjectPropertyAddress(
      mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyStreams),
      mScope: CMIOObjectPropertyScope(kCMIODevicePropertyScopeOutput),
      mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
    )
    var size: UInt32 = 0
    guard
      CMIOObjectGetPropertyDataSize(dev, &streamsAddr, 0, nil, &size) == kCMIOHardwareNoError,
      size >= MemoryLayout<CMIOStreamID>.size
    else {
      return
    }

    let count = Int(size) / MemoryLayout<CMIOStreamID>.size
    var streams = [CMIOStreamID](repeating: 0, count: count)
    var used: UInt32 = 0
    guard
      CMIOObjectGetPropertyData(dev, &streamsAddr, 0, nil, size, &used, &streams)
        == kCMIOHardwareNoError,
      let sinkId = streams.first
    else {
      return
    }

    var queueUnmanaged: Unmanaged<CMSimpleQueue>?
    let copyStatus = CMIOStreamCopyBufferQueue(
      sinkId,
      { _, refcon, _ in
        if let refcon {
          Unmanaged<CMSampleBuffer>.fromOpaque(refcon).release()
        }
      },
      nil,
      &queueUnmanaged
    )
    guard copyStatus == kCMIOHardwareNoError, let queue = queueUnmanaged?.takeRetainedValue() else {
      return
    }

    self.sinkStreamId = sinkId
    self.sinkQueue = queue
    if CMIODeviceStartStream(dev, sinkId) == kCMIOHardwareNoError {
      self.sinkStarted = true
    }
  }

  private func observeDemandProperties(on dev: CMIODeviceID) {
    for sel in [Self.fourCcClientCount, Self.fourCcFormatInfo] {
      var addr = CMIOObjectPropertyAddress(
        mSelector: sel,
        mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
        mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
      )
      CMIOObjectAddPropertyListenerBlock(dev, &addr, ioQueue) { [weak self] _, _ in
        self?.pollAndForwardDemandProperties(on: dev)
      }
    }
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
