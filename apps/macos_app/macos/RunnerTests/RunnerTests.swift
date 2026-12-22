import Cocoa
import CoreMediaIO
import CoreImage
import FlutterMacOS
import XCTest

@testable import LensBridge

class RunnerTests: XCTestCase {

  private let bounds1080p = CGRect(x: 0, y: 0, width: 1920, height: 1080)

  private func solid(_ width: CGFloat, _ height: CGFloat) -> CIImage {
    CIImage(color: CIColor.white).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
  }

  func testRotatedPortraitFrameIsPillarboxedNotStretched() {
    // 1920x1080 rotated by 90 degrees becomes 1080x1920.
    let fitted = FrameProcessorPipeline.aspectPreservingFit(solid(1080, 1920), into: bounds1080p)
    XCTAssertEqual(fitted.extent, bounds1080p)
    // Content is scaled uniformly to 607.5x1080 and centered.
    let ctx = CIContext()
    var px = [UInt8](repeating: 0, count: 4)
    func sample(_ x: CGFloat, _ y: CGFloat) -> UInt8 {
      ctx.render(
        fitted, toBitmap: &px, rowBytes: 4,
        bounds: CGRect(x: x, y: y, width: 1, height: 1),
        format: .RGBA8, colorSpace: nil)
      return px[0]
    }
    XCTAssertEqual(sample(960, 540), 255, "center shows the picture")
    XCTAssertEqual(sample(100, 540), 0, "left bar is black")
    XCTAssertEqual(sample(1820, 540), 0, "right bar is black")
  }

  func testSameOrientationFillsByCenterCropping() {
    // 4:3 into 16:9 scales by width and crops top and bottom.
    let fitted = FrameProcessorPipeline.aspectPreservingFit(solid(1440, 1080), into: bounds1080p)
    XCTAssertEqual(fitted.extent, bounds1080p)
    // Exact 16:9 at another size maps 1:1 onto the bounds.
    let scaled = FrameProcessorPipeline.aspectPreservingFit(solid(1280, 720), into: bounds1080p)
    XCTAssertEqual(scaled.extent, bounds1080p)
  }

  private func nv12Buffer(_ width: Int, _ height: Int) -> CVPixelBuffer {
    var buf: CVPixelBuffer?
    let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
    CVPixelBufferCreate(
      kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      attrs as CFDictionary, &buf)
    return buf!
  }

  private func size(_ b: CVPixelBuffer) -> [Int] {
    [CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(b)]
  }

  func testOutputFollowsConsumerFormatAndPoolsRebuildOnChange() {
    let pipeline = FrameProcessorPipeline()
    let input = nv12Buffer(1920, 1080)

    // Default 1080p consumer, no effects, no rotation: zero-copy passthrough.
    XCTAssertTrue(pipeline.processFrame(input, rotationQuadrant: 0, wireMirror: false) === input)

    // Zoom picks 1280x720: frames are scaled down, rotated or not.
    pipeline.setOutputDimensions(width: 1280, height: 720)
    XCTAssertEqual(size(pipeline.processFrame(input, rotationQuadrant: 0, wireMirror: false)), [1280, 720])
    XCTAssertEqual(size(pipeline.processFrame(input, rotationQuadrant: 1, wireMirror: false)), [1280, 720])

    // Back to 1080p: the cached 720p pool must not be reused.
    pipeline.setOutputDimensions(width: 1920, height: 1080)
    XCTAssertEqual(size(pipeline.processFrame(input, rotationQuadrant: 1, wireMirror: false)), [1920, 1080])
  }

  // MARK: - CMIO listener bookkeeping

  /// Records listener adds and removes instead of touching CoreMediaIO.
  private final class ListenerLog {
    var added: [(CMIOObjectID, CMIOObjectPropertySelector)] = []
    var removed: [(CMIOObjectID, CMIOObjectPropertySelector)] = []

    func registry(queue: DispatchQueue = DispatchQueue(label: "test.cmio")) -> CMIOListenerRegistry {
      CMIOListenerRegistry(
        queue: queue,
        add: { [unowned self] object, address, _, _ in
          self.added.append((object, address.mSelector))
          return OSStatus(kCMIOHardwareNoError)
        },
        remove: { [unowned self] object, address, _, _ in
          self.removed.append((object, address.mSelector))
          return OSStatus(kCMIOHardwareNoError)
        }
      )
    }
  }

  func testListenerRegistryRemovesOnlyTheGivenObjectsListeners() {
    let log = ListenerLog()
    let registry = log.registry()
    registry.add(object: 7, selector: 0x636C_6E74) { _, _ in }
    registry.add(object: 7, selector: 0x666D_7469) { _, _ in }
    registry.add(object: 1, selector: 0x6465_7623) { _, _ in }

    registry.removeAll(on: 7)
    XCTAssertEqual(log.removed.map { $0.0 }, [7, 7])
    XCTAssertEqual(log.removed.map { $0.1 }, [0x636C_6E74, 0x666D_7469])
    XCTAssertEqual(registry.count, 1)

    registry.removeAll()
    XCTAssertEqual(registry.count, 0)
    XCTAssertEqual(log.removed.count, 3)
  }

  func testSinkConnectorStopRemovesEveryListenerItAdded() {
    let log = ListenerLog()
    let connector = CMIOSinkConnector(listeners: log.registry())

    connector.start()
    let installed = connector.installedListenerCount
    XCTAssertGreaterThanOrEqual(installed, 1, "watches the system device list")

    connector.stop()
    XCTAssertEqual(connector.installedListenerCount, 0)
    XCTAssertEqual(log.removed.count, log.added.count)

    // A restart installs the same listeners again rather than nothing (or duplicates).
    connector.start()
    XCTAssertEqual(connector.installedListenerCount, installed)
    connector.stop()
  }
}
