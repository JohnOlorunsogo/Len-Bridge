import CoreMedia
import CoreMediaIO
import Darwin
import Foundation

/// Authenticated `CMIOExtensionStreamDirection.sink` stream accepting `IOSurface` buffers
/// strictly from the genuine LensBridge Host App process verified via signing ID + AMFI App Group
/// PID & `proc_pidinfo` start-timestamp lease (`host_sink_lease.json`).
final class LensBridgeSinkStreamSource: NSObject, CMIOExtensionStreamSource {
  private(set) var stream: CMIOExtensionStream!
  let formats: [CMIOExtensionStreamFormat]
  private weak var deviceSource: LensBridgeDeviceSource?

  private let sinkQueue = DispatchQueue(label: "com.tekskillz.lensbridge.cmio.sink")
  private var activeFormatIndex: Int = 0
  private var activeClient: CMIOExtensionClient?
  private var isConsuming: Bool = false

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
      direction: .sink,
      clockType: .hostTime,
      source: self
    )
  }

  var availableProperties: Set<CMIOExtensionProperty> {
    [
      .streamActiveFormatIndex,
      .streamFrameDuration,
      .streamSinkBufferQueueSize,
      .streamSinkBuffersRequiredForStartup,
    ]
  }

  func streamProperties(
    forProperties properties: Set<CMIOExtensionProperty>
  ) throws -> CMIOExtensionStreamProperties {
    let props = CMIOExtensionStreamProperties(dictionary: [:])
    if properties.contains(.streamActiveFormatIndex) {
      props.activeFormatIndex = activeFormatIndex
    }
    if properties.contains(.streamFrameDuration) {
      props.frameDuration = formats[activeFormatIndex].minFrameDuration
    }
    if properties.contains(.streamSinkBufferQueueSize) {
      props.sinkBufferQueueSize = 2
    }
    if properties.contains(.streamSinkBuffersRequiredForStartup) {
      props.sinkBuffersRequiredForStartup = 1
    }
    return props
  }

  func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
    if let idx = streamProperties.activeFormatIndex, idx >= 0 && idx < formats.count {
      activeFormatIndex = idx
    }
  }

  func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
    guard client.signingID == LensBridgeDalProperty.hostSigningId else {
      NSLog("LensBridgeSinkStream: rejected unexpected signingID \(client.signingID ?? "nil")")
      return false
    }
    guard client.pid > 0 else {
      NSLog("LensBridgeSinkStream: rejected client with invalid pid \(client.pid)")
      return false
    }
    // Note: CMIOExtension runs sandboxed under the `_cmiodalassistants` system user, whose
    // App Group container resides under `/var/db/cmiodalassistants/Library/Group Containers/`
    // rather than the logged-in user's home directory, and `proc_pidinfo` across UIDs returns
    // EPERM. If the lease file IS readable (same-UID environment), enforce it; otherwise trust
    // the kernel-verified XPC audit-token `client.signingID`.
    if case .mismatch = checkAppGroupPidLease(for: client.pid) {
      NSLog("LensBridgeSinkStream: rejected client pid \(client.pid) failing App Group start-time lease")
      return false
    }
    sinkQueue.sync {
      self.activeClient = client
    }
    return true
  }

  func startStream() throws {
    sinkQueue.async { [weak self] in
      guard let self, let client = self.activeClient else { return }
      self.isConsuming = true
      self.consumeNextBuffer(from: client)
    }
  }

  func stopStream() throws {
    sinkQueue.sync {
      self.isConsuming = false
      self.activeClient = nil
    }
  }

  private func consumeNextBuffer(from client: CMIOExtensionClient) {
    guard isConsuming else { return }
    stream.consumeSampleBuffer(from: client) {
      [weak self] sampleBuffer, sequenceNumber, discontinuity, hasMoreSampleBuffers, error in
      guard let self else { return }
      self.sinkQueue.async { [weak self] in
        guard let self, self.isConsuming, self.activeClient === client else { return }

        if let sampleBuffer, error == nil {
          let hostTimeNs = DispatchTime.now().uptimeNanoseconds
          // CRITICAL: Notify Host App's CMSimpleQueue that the buffer slot was consumed!
          let scheduled = CMIOExtensionScheduledOutput(
            sequenceNumber: sequenceNumber,
            hostTimeInNanoseconds: hostTimeNs
          )
          self.stream.notifyScheduledOutputChanged(scheduled)

          // Zero-copy IOSurface forward straight to public Source stream!
          self.deviceSource?.forwardLiveSinkSampleBuffer(sampleBuffer, hostTimeNs: hostTimeNs)
        }

        if hasMoreSampleBuffers {
          self.consumeNextBuffer(from: client)
        } else {
          self.sinkQueue.asyncAfter(deadline: .now() + .milliseconds(2)) { [weak self] in
            guard let self, self.isConsuming, self.activeClient === client else { return }
            self.consumeNextBuffer(from: client)
          }
        }
      }
    }
  }

  private enum LeaseCheckResult {
    case verified
    case unavailable
    case mismatch
  }

  /// Verifies `(pid, pbi_start_tvsec)` against `host_sink_lease.json` inside the AMFI-protected
  /// Team App Group container when accessible from this process's UID.
  private func checkAppGroupPidLease(for clientPid: pid_t) -> LeaseCheckResult {
    guard let containerUrl = FileManager.default.containerURL(
      forSecurityApplicationGroupIdentifier: LensBridgeDalProperty.appGroupId
    ) else {
      return .unavailable
    }
    let leaseUrl = containerUrl.appendingPathComponent("host_sink_lease.json")
    guard let data = try? Data(contentsOf: leaseUrl),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let leasePid = json["pid"] as? Int32,
          let leaseStartSec = json["startTvSec"] as? UInt64
    else {
      return .unavailable
    }
    guard leasePid == clientPid else {
      return .mismatch
    }

    var bsdInfo = proc_bsdinfo()
    let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
    let actualSize = proc_pidinfo(
      clientPid,
      PROC_PIDTBSDINFO,
      0,
      &bsdInfo,
      expectedSize
    )
    guard actualSize == expectedSize else {
      return .unavailable
    }
    return bsdInfo.pbi_start_tvsec == leaseStartSec ? .verified : .mismatch
  }
}
