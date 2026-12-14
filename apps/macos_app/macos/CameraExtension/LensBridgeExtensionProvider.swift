import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation

/// Custom 18-character CoreMediaIO DAL property keys (`4cc_<4char>_glob_0000`) bridged to Host App.
enum LensBridgeDalProperty {
  static let activeClientCount = CMIOExtensionProperty(rawValue: "4cc_clnt_glob_0000")
  static let activeFormatInfo = CMIOExtensionProperty(rawValue: "4cc_fmti_glob_0000")
  static let appGroupId = "A94Y64M4JL.com.tekskillz.lensbridge"
  static let hostSigningId = "com.tekskillz.lensbridge"
  static let linkedAudioUid = "LensBridgeAudio_UID"
}

/// Top-level `CMIOExtensionProviderSource` hosting `"LensBridge Camera"`.
final class LensBridgeExtensionProviderSource: NSObject, CMIOExtensionProviderSource {
  private(set) var provider: CMIOExtensionProvider!
  private var deviceSource: LensBridgeDeviceSource!

  init(clientQueue: DispatchQueue?) {
    super.init()
    provider = CMIOExtensionProvider(source: self, clientQueue: clientQueue)
    deviceSource = LensBridgeDeviceSource(localizedName: "LensBridge Camera")
    do {
      try provider.addDevice(deviceSource.device)
    } catch {
      NSLog("LensBridgeCameraExtension: failed to add virtual camera device: \(error)")
    }
  }

  func connect(to client: CMIOExtensionClient) throws {}

  func disconnect(from client: CMIOExtensionClient) {}

  var availableProperties: Set<CMIOExtensionProperty> {
    [.providerManufacturer]
  }

  func providerProperties(
    forProperties properties: Set<CMIOExtensionProperty>
  ) throws -> CMIOExtensionProviderProperties {
    let providerProperties = CMIOExtensionProviderProperties(dictionary: [:])
    if properties.contains(.providerManufacturer) {
      providerProperties.manufacturer = "Tekskillz Technology LLC"
    }
    return providerProperties
  }

  func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {}
}

/// Virtual camera device exposing a public Source stream (for Zoom/Meet/FaceTime) and an
/// authenticated Sink stream (fed zero-copy `IOSurface` frames by the LensBridge Host App).
final class LensBridgeDeviceSource: NSObject, CMIOExtensionDeviceSource {
  private(set) var device: CMIOExtensionDevice!
  private var sourceStreamSource: LensBridgeSourceStreamSource!
  private var sinkStreamSource: LensBridgeSinkStreamSource!

  private let stateLock = NSLock()
  private var _consumerCount: UInt32 = 0
  private var _formatSummary: String = "1920x1080@60"

  init(localizedName: String) {
    super.init()
    let deviceID = UUID(uuidString: "9C4E4C42-3130-4A52-9E11-4C454E534252") ?? UUID()
    device = CMIOExtensionDevice(
      localizedName: localizedName,
      deviceID: deviceID,
      legacyDeviceID: "com.tekskillz.lensbridge.camera",
      source: self
    )

    let formats = Self.buildSupportedFormats()
    sourceStreamSource = LensBridgeSourceStreamSource(
      localizedName: "LensBridge Video",
      streamID: UUID(uuidString: "9C4E4C42-3130-4A52-9E11-000000000001") ?? UUID(),
      formats: formats,
      deviceSource: self
    )
    sinkStreamSource = LensBridgeSinkStreamSource(
      localizedName: "LensBridge Host Sink",
      streamID: UUID(uuidString: "9C4E4C42-3130-4A52-9E11-000000000002") ?? UUID(),
      formats: formats,
      deviceSource: self
    )

    do {
      try device.addStream(sourceStreamSource.stream)
      try device.addStream(sinkStreamSource.stream)
    } catch {
      NSLog("LensBridgeCameraExtension: failed to attach source/sink streams: \(error)")
    }
  }

  static func buildSupportedFormats() -> [CMIOExtensionStreamFormat] {
    let specs: [(Int32, Int32, Int)] = [
      (1920, 1080, 60),
      (1920, 1080, 30),
      (1280, 720, 60),
      (1280, 720, 30),
      (3840, 2160, 60),
    ]
    var out: [CMIOExtensionStreamFormat] = []
    for (w, h, fps) in specs {
      var desc: CMFormatDescription?
      CMVideoFormatDescriptionCreate(
        allocator: kCFAllocatorDefault,
        codecType: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        width: w,
        height: h,
        extensions: nil,
        formatDescriptionOut: &desc
      )
      if let desc {
        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        out.append(
          CMIOExtensionStreamFormat(
            formatDescription: desc,
            maxFrameDuration: frameDuration,
            minFrameDuration: frameDuration,
            validFrameDurations: nil
          )
        )
      }
    }
    return out
  }

  func updateConsumerDemand(delta: Int, formatSummary: String?) {
    stateLock.lock()
    let next = max(0, Int(_consumerCount) + delta)
    _consumerCount = UInt32(next)
    if let formatSummary {
      _formatSummary = formatSummary
    }
    let countStr = "\(_consumerCount)" as NSString
    let fmtStr = _formatSummary as NSString
    stateLock.unlock()

    device.notifyPropertiesChanged([
      LensBridgeDalProperty.activeClientCount: CMIOExtensionPropertyState(
        value: countStr,
        attributes: .readOnlyPropertyAttribute
      ),
      LensBridgeDalProperty.activeFormatInfo: CMIOExtensionPropertyState(
        value: fmtStr,
        attributes: .readOnlyPropertyAttribute
      ),
    ])
  }

  func forwardLiveSinkSampleBuffer(_ sampleBuffer: CMSampleBuffer, hostTimeNs: UInt64) {
    sourceStreamSource.enqueueLiveSampleBuffer(sampleBuffer, hostTimeNs: hostTimeNs)
  }

  var availableProperties: Set<CMIOExtensionProperty> {
    [
      .deviceTransportType,
      .deviceModel,
      .deviceLinkedCoreAudioDeviceUID,
      LensBridgeDalProperty.activeClientCount,
      LensBridgeDalProperty.activeFormatInfo,
    ]
  }

  func deviceProperties(
    forProperties properties: Set<CMIOExtensionProperty>
  ) throws -> CMIOExtensionDeviceProperties {
    let props = CMIOExtensionDeviceProperties(dictionary: [:])
    if properties.contains(.deviceTransportType) {
      // kIOAudioDeviceTransportTypeVirtual ('virt')
      props.transportType = 0x7669_7274
    }
    if properties.contains(.deviceModel) {
      props.model = "LensBridge Continuity Camera"
    }
    if properties.contains(.deviceLinkedCoreAudioDeviceUID) {
      props.linkedCoreAudioDeviceUID = LensBridgeDalProperty.linkedAudioUid
    }
    stateLock.lock()
    let countStr = "\(_consumerCount)" as NSString
    let fmtStr = _formatSummary as NSString
    stateLock.unlock()

    if properties.contains(LensBridgeDalProperty.activeClientCount) {
      props.setPropertyState(
        CMIOExtensionPropertyState(value: countStr, attributes: .readOnlyPropertyAttribute),
        forProperty: LensBridgeDalProperty.activeClientCount
      )
    }
    if properties.contains(LensBridgeDalProperty.activeFormatInfo) {
      props.setPropertyState(
        CMIOExtensionPropertyState(value: fmtStr, attributes: .readOnlyPropertyAttribute),
        forProperty: LensBridgeDalProperty.activeFormatInfo
      )
    }
    return props
  }

  func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}
}
