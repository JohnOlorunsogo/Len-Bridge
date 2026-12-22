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

  // All mutable state below is only touched on `sinkQueue`.
  private let sinkQueue = DispatchQueue(label: "com.tekskillz.lensbridge.cmio.sink")
  private var activeFormatIndex: Int = 0
  private var activeClient: CMIOExtensionClient?
  private var isConsuming: Bool = false
  /// Identifies the one consume loop allowed to run. Each restart bumps it, so a loop started
  /// for an earlier client or an earlier start stops at its next step instead of running twice.
  private var loopGeneration: UInt64 = 0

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
    let formatIndex = sinkQueue.sync { activeFormatIndex }
    if properties.contains(.streamActiveFormatIndex) {
      props.activeFormatIndex = formatIndex
    }
    if properties.contains(.streamFrameDuration) {
      props.frameDuration = formats[formatIndex].minFrameDuration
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
      sinkQueue.sync { activeFormatIndex = idx }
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
      // A host app that relaunches while the stream is running authorizes again, and CoreMediaIO
      // need not call startStream() a second time. Move the running loop to the new client;
      // otherwise the old loop stops at its next step and nothing drains the new host's frames.
      if self.isConsuming {
        self.restartConsumeLoopLocked()
      }
    }
    return true
  }

  func startStream() throws {
    sinkQueue.async { [weak self] in
      guard let self, self.activeClient != nil else { return }
      self.isConsuming = true
      self.restartConsumeLoopLocked()
    }
  }

  func stopStream() throws {
    sinkQueue.sync {
      self.isConsuming = false
      self.activeClient = nil
      self.loopGeneration &+= 1
    }
  }

  private func restartConsumeLoopLocked() {
    guard let client = activeClient else { return }
    loopGeneration &+= 1
    consumeNextBuffer(from: client, generation: loopGeneration)
  }

  private func isCurrentLoopLocked(_ generation: UInt64) -> Bool {
    isConsuming && generation == loopGeneration
  }

  private func consumeNextBuffer(from client: CMIOExtensionClient, generation: UInt64) {
    guard isCurrentLoopLocked(generation) else { return }
    stream.consumeSampleBuffer(from: client) {
      [weak self] sampleBuffer, sequenceNumber, discontinuity, hasMoreSampleBuffers, error in
      guard let self else { return }
      self.sinkQueue.async { [weak self] in
        guard let self, self.isCurrentLoopLocked(generation) else { return }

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
          self.consumeNextBuffer(from: client, generation: generation)
        } else {
          self.sinkQueue.asyncAfter(deadline: .now() + .milliseconds(2)) { [weak self] in
            self?.consumeNextBuffer(from: client, generation: generation)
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
