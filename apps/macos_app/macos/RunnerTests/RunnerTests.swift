import Cocoa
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
}
