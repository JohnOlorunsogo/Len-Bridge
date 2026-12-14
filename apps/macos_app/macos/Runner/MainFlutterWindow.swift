import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private let hostCoordinator = LensBridgeHostCoordinator()

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = NSRect(x: self.frame.origin.x, y: self.frame.origin.y, width: 980, height: 680)
    self.contentViewController = flutterViewController
    self.minSize = NSSize(width: 420, height: 520)
    self.title = "LensBridge"
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    hostCoordinator.attach(to: flutterViewController)

    super.awakeFromNib()
  }
}
