import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Real-time hardware `VTDecompressionSession` receiving zero-copy HVCC (HEVC) and AVCC (H.264)
/// slices + stripped `VPS/SPS/PPS` parameter sets directly from Rust (`c_media.rs`) via C-ABI.
final class VideoToolboxDecoder {
  typealias DecodedFrameHandler = (
    _ pixelBuffer: CVPixelBuffer,
    _ hostPtsNs: UInt64,
    _ rotationQuadrant: UInt8,
    _ mirrorHorizontal: Bool
  ) -> Void

  private let decodeQueue = DispatchQueue(
    label: "com.tekskillz.lensbridge.videotoolbox",
    qos: .userInteractive
  )
  private var session: VTDecompressionSession?
  private var formatDescription: CMVideoFormatDescription?
  private var cachedCodecId: UInt32 = UInt32.max
  private var cachedVps = Data()
  private var cachedSps = Data()
  private var cachedPps = Data()
  private var loggedDecodeErrors: Int = 0
  private let onDecodedFrame: DecodedFrameHandler

  init(onDecodedFrame: @escaping DecodedFrameHandler) {
    self.onDecodedFrame = onDecodedFrame
  }

  deinit {
    stop()
  }

  /// Registers this decoder as the active C-ABI video sink inside `lensbridge-ffi`.
  func start() {
    let unmanaged = Unmanaged.passUnretained(self).toOpaque()
    lensbridge_register_video_sink(unmanaged) { userCtx, framePtr in
      guard let userCtx, let framePtr else { return }
      let decoder = Unmanaged<VideoToolboxDecoder>.fromOpaque(userCtx).takeUnretainedValue()
      decoder.handleIncomingRustFrame(framePtr.pointee)
    }
  }

  /// Unregisters the C-ABI callback and tears down the `VTDecompressionSession`.
  func stop() {
    lensbridge_unregister_video_sink()
    decodeQueue.sync {
      if let session {
        VTDecompressionSessionInvalidate(session)
      }
      session = nil
      formatDescription = nil
    }
  }

  private func handleIncomingRustFrame(_ view: LensBridgeVideoFrameView) {
    // Copy parameter sets only when non-empty (~80 bytes on IDR/format change), and copy the
    // compact compressed HVCC/AVCC slice (~3–45 KB) onto a CMBlockBuffer-managed buffer so Rust's
    // UDP receive thread returns immediately without blocking on GPU decode.
    let vpsData =
      (view.vps_ptr != nil && view.vps_len > 0)
      ? Data(bytes: view.vps_ptr, count: view.vps_len) : nil
    let spsData =
      (view.sps_ptr != nil && view.sps_len > 0)
      ? Data(bytes: view.sps_ptr, count: view.sps_len) : nil
    let ppsData =
      (view.pps_ptr != nil && view.pps_len > 0)
      ? Data(bytes: view.pps_ptr, count: view.pps_len) : nil

    let nalsData =
      (view.hvcc_nals_ptr != nil && view.hvcc_nals_len > 0)
      ? Data(bytes: view.hvcc_nals_ptr, count: view.hvcc_nals_len) : Data()

    let codecId = view.codec_id
    let hostPtsNs = view.mac_host_pts_ns
    let rot = view.rotation_quadrant
    let mirror = view.mirror_horizontal

    decodeQueue.async { [weak self] in
      self?.decodeAccessUnitOnQueue(
        codecId: codecId,
        vps: vpsData,
        sps: spsData,
        pps: ppsData,
        hvccNals: nalsData,
        hostPtsNs: hostPtsNs,
        rotationQuadrant: rot,
        mirrorHorizontal: mirror
      )
    }
  }

  private func decodeAccessUnitOnQueue(
    codecId: UInt32,
    vps: Data?,
    sps: Data?,
    pps: Data?,
    hvccNals: Data,
    hostPtsNs: UInt64,
    rotationQuadrant: UInt8,
    mirrorHorizontal: Bool
  ) {
    if let sps, let pps {
      let vpsVal = vps ?? Data()
      let hasRequiredParams = (codecId != 0) || !vpsVal.isEmpty
      if hasRequiredParams {
        let changed =
          codecId != cachedCodecId || vpsVal != cachedVps || sps != cachedSps || pps != cachedPps
        if changed || session == nil {
          rebuildDecompressionSession(codecId: codecId, vps: vpsVal, sps: sps, pps: pps)
        }
      }
    }

    guard !hvccNals.isEmpty, let session, let formatDescription else {
      return
    }

    let length = hvccNals.count
    var blockBuffer: CMBlockBuffer?
    let allocStatus = CMBlockBufferCreateWithMemoryBlock(
      allocator: kCFAllocatorDefault,
      memoryBlock: nil,
      blockLength: length,
      blockAllocator: kCFAllocatorDefault,
      customBlockSource: nil,
      offsetToData: 0,
      dataLength: length,
      flags: kCMBlockBufferAssureMemoryNowFlag,
      blockBufferOut: &blockBuffer
    )
    guard allocStatus == kCMBlockBufferNoErr, let blockBuffer else { return }

    let replaceStatus = hvccNals.withUnsafeBytes { rawBuf -> OSStatus in
      guard let base = rawBuf.baseAddress else { return -1 }
      return CMBlockBufferReplaceDataBytes(
        with: base,
        blockBuffer: blockBuffer,
        offsetIntoDestination: 0,
        dataLength: length
      )
    }
    guard replaceStatus == kCMBlockBufferNoErr else { return }

    var timing = CMSampleTimingInfo(
      duration: CMTime(value: 1, timescale: 60),
      presentationTimeStamp: CMTime(value: CMTimeValue(hostPtsNs), timescale: 1_000_000_000),
      decodeTimeStamp: .invalid
    )
    var sampleSize = length
    var sampleBuffer: CMSampleBuffer?
    let sbStatus = CMSampleBufferCreateReady(
      allocator: kCFAllocatorDefault,
      dataBuffer: blockBuffer,
      formatDescription: formatDescription,
      sampleCount: 1,
      sampleTimingEntryCount: 1,
      sampleTimingArray: &timing,
      sampleSizeEntryCount: 1,
      sampleSizeArray: &sampleSize,
      sampleBufferOut: &sampleBuffer
    )
    guard sbStatus == noErr, let sampleBuffer else { return }

    var infoFlags = VTDecodeInfoFlags()
    let decodeStatus = VTDecompressionSessionDecodeFrame(
      session,
      sampleBuffer: sampleBuffer,
      flags: [._1xRealTimePlayback, ._EnableAsynchronousDecompression],
      infoFlagsOut: &infoFlags
    ) { [weak self] status, _, imageBuffer, _, _ in
      guard let self else { return }
      guard status == noErr, let imageBuffer else {
        self.decodeQueue.async { [weak self] in
          guard let self else { return }
          if self.loggedDecodeErrors < 8 {
            self.loggedDecodeErrors += 1
            NSLog("LensBridge VideoToolboxDecoder: async frame decode failed (\(status))")
          }
          if (status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr),
            let activeSession = self.session
          {
            VTDecompressionSessionInvalidate(activeSession)
            self.session = nil
          }
        }
        return
      }
      self.onDecodedFrame(imageBuffer, hostPtsNs, rotationQuadrant, mirrorHorizontal)
    }
    if decodeStatus != noErr {
      if loggedDecodeErrors < 8 {
        loggedDecodeErrors += 1
        NSLog("LensBridge VideoToolboxDecoder: VTDecompressionSessionDecodeFrame failed (\(decodeStatus))")
      }
      if decodeStatus == kVTInvalidSessionErr || decodeStatus == kVTVideoDecoderMalfunctionErr {
        VTDecompressionSessionInvalidate(session)
        self.session = nil
      }
    }
  }

  private func rebuildDecompressionSession(
    codecId: UInt32,
    vps: Data,
    sps: Data,
    pps: Data
  ) {
    if let existing = session {
      VTDecompressionSessionInvalidate(existing)
      session = nil
    }
    formatDescription = nil

    var newDesc: CMFormatDescription?
    let descStatus: OSStatus =
      if codecId == 0 {
        // HEVC (H.265): VPS + SPS + PPS
        vps.withUnsafeBytes { vpsRaw in
          sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
              guard
                let vp = vpsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                let sp = spsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                let pp = ppsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
              else { return -1 }
              let ptrs: [UnsafePointer<UInt8>] = [vp, sp, pp]
              let sizes: [Int] = [vps.count, sps.count, pps.count]
              return ptrs.withUnsafeBufferPointer { ptrBuf in
                sizes.withUnsafeBufferPointer { sizeBuf in
                  CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 3,
                    parameterSetPointers: ptrBuf.baseAddress!,
                    parameterSetSizes: sizeBuf.baseAddress!,
                    nalUnitHeaderLength: 4,
                    extensions: nil,
                    formatDescriptionOut: &newDesc
                  )
                }
              }
            }
          }
        }
      } else {
        // AVC (H.264): SPS + PPS
        sps.withUnsafeBytes { spsRaw in
          pps.withUnsafeBytes { ppsRaw in
            guard
              let sp = spsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
              let pp = ppsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            else { return -1 }
            let ptrs: [UnsafePointer<UInt8>] = [sp, pp]
            let sizes: [Int] = [sps.count, pps.count]
            return ptrs.withUnsafeBufferPointer { ptrBuf in
              sizes.withUnsafeBufferPointer { sizeBuf in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                  allocator: kCFAllocatorDefault,
                  parameterSetCount: 2,
                  parameterSetPointers: ptrBuf.baseAddress!,
                  parameterSetSizes: sizeBuf.baseAddress!,
                  nalUnitHeaderLength: 4,
                  formatDescriptionOut: &newDesc
                )
              }
            }
          }
        }
      }

    guard descStatus == noErr, let newDesc else {
      NSLog("LensBridge VideoToolboxDecoder: format description creation failed (\(descStatus))")
      return
    }

    let decoderSpec: [CFString: Any] = [
      kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true
    ]
    let destPixelAttrs: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
      kCVPixelBufferMetalCompatibilityKey: true,
    ]

    var newSession: VTDecompressionSession?
    let createStatus = VTDecompressionSessionCreate(
      allocator: kCFAllocatorDefault,
      formatDescription: newDesc,
      decoderSpecification: decoderSpec as CFDictionary,
      imageBufferAttributes: destPixelAttrs as CFDictionary,
      outputCallback: nil,
      decompressionSessionOut: &newSession
    )
    guard createStatus == noErr, let newSession else {
      NSLog("LensBridge VideoToolboxDecoder: VTDecompressionSessionCreate failed (\(createStatus))")
      return
    }

    VTSessionSetProperty(
      newSession,
      key: kVTDecompressionPropertyKey_RealTime,
      value: kCFBooleanTrue
    )

    cachedCodecId = codecId
    cachedVps = vps
    cachedSps = sps
    cachedPps = pps
    formatDescription = newDesc
    session = newSession
  }
}
