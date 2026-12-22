import AppKit
import FlutterMacOS
import Foundation
import SystemExtensions

/// Central macOS native media & system-extension coordinator binding:
/// 1. `VideoToolboxDecoder` (Rust C-ABI -> HW `IOSurface` decode)
/// 2. `FrameProcessorPipeline` (ANE Portrait, Studio Light, Center Stage, Desk View, `MetalFX` 4K)
/// 3. `PreviewTextureBridge` (Zero-copy 60fps `FlutterTexture`)
/// 4. `CMIOSinkConnector` (App Group lease + `4cc_*` demand + Sink queue push)
/// 5. `OSSystemExtensionManager` (`com.tekskillz.lensbridge.cameraextension` installer)
/// 6. 1-Click CoreAudio HAL Virtual Microphone installer (`LensBridgeAudio.driver`)
final class LensBridgeHostCoordinator: NSObject, OSSystemExtensionRequestDelegate {
  static let channelName = "com.tekskillz.lensbridge/macos_native"
  static let cameraExtensionBundleId = "com.tekskillz.lensbridge.cameraextension"
  static let installedAudioHalPath = "/Library/Audio/Plug-Ins/HAL/LensBridgeAudio.driver"

  private weak var hostWindow: NSWindow?
  private var pluginRegistrar: FlutterPluginRegistrar?
  private var statusItem: NSStatusItem?
  private var statusSummaryMenuItem: NSMenuItem?
  private var methodChannel: FlutterMethodChannel?
  private var previewBridge: PreviewTextureBridge?
  private let frameProcessor = FrameProcessorPipeline()
  private let cmioConnector = CMIOSinkConnector()
  private var decoder: VideoToolboxDecoder?
  private var bleManager: BleProximityManager?
  private var diagnosticTimer: DispatchSourceTimer?
  private var diagnosticTick: UInt64 = 0

  private var extensionStatus: String = "checking"
  private var pendingActivationResult: FlutterResult?

  func attach(to flutterViewController: FlutterViewController) {
    self.hostWindow = flutterViewController.view.window
    setupMenuBarStatusItem()

    let registrar = flutterViewController.registrar(forPlugin: "LensBridgeHostCoordinator")
    self.pluginRegistrar = registrar
    let preview = PreviewTextureBridge(
      textureRegistry: registrar.textures,
      registryProvider: { [weak self] in self?.pluginRegistrar?.textures }
    )
    self.previewBridge = preview

    let channel = FlutterMethodChannel(
      name: Self.channelName,
      binaryMessenger: registrar.messenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handleMethodCall(call, result: result)
    }
    self.methodChannel = channel

    // Initialize POSIX /lensbridge_audio_v1 (0644) shared memory for CoreAudio virtual mic.
    _ = lensbridge_init_audio_shm(1)

    let vtDecoder = VideoToolboxDecoder { [weak self] pixelBuffer, hostPtsNs, rot, mirror in
      guard let self else { return }
      let processed = self.frameProcessor.processFrame(
        pixelBuffer,
        rotationQuadrant: rot,
        wireMirror: mirror
      )
      self.previewBridge?.publishFrame(processed)
      self.cmioConnector.enqueueFrame(processed, hostPtsNs: hostPtsNs)
    }
    vtDecoder.start()
    self.decoder = vtDecoder

    cmioConnector.onConsumerFormatChanged = { [weak self] width, height in
      self?.frameProcessor.setOutputDimensions(width: width, height: height)
    }
    cmioConnector.start()
    refreshExtensionPresenceStatus()

    let ble = BleProximityManager { [weak self] data in
      if let jsonStr = String(data: data, encoding: .utf8) {
        DispatchQueue.main.async {
          self?.methodChannel?.invokeMethod("onBleProximityEndpoint", arguments: jsonStr)
        }
      }
    }
    self.bleManager = ble

    if CommandLine.arguments.contains("--activate-camera-extension") {
      activateCameraExtension(result: nil)
    }
  }

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "getPreviewTextureId":
      let id = previewBridge?.ensureRegistered(using: pluginRegistrar?.textures) ?? -1
      result(id)

    case "getSystemIntegrationStatus":
      refreshExtensionPresenceStatus()
      result([
        "cameraExtensionStatus": extensionStatus,
        "virtualMicInstalled": FileManager.default.fileExists(atPath: Self.installedAudioHalPath),
        "runningFromApplications": Bundle.main.bundlePath.hasPrefix("/Applications/"),
        "localIpv4Addresses": Self.discoverLocalIpv4Addresses(),
      ])

    case "activateCameraExtension":
      activateCameraExtension(result: result)

    case "openSystemExtensionSettings":
      if let url = URL(
        string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"
      ) {
        NSWorkspace.shared.open(url)
      }
      result(true)

    case "installVirtualMicrophoneDriver":
      installVirtualMicDriverWithAdminPrompt(result: result)

    case "updateContinuityEffects":
      guard let args = call.arguments as? [String: Any] else {
        result(false)
        return
      }
      let next = MacContinuityEffectsState(
        portraitBokeh: args["portraitBokeh"] as? Bool ?? false,
        portraitBlurStrength: args["portraitBlurStrength"] as? Double ?? 0.65,
        studioLight: args["studioLight"] as? Bool ?? false,
        studioLightIntensity: args["studioLightIntensity"] as? Double ?? 0.55,
        centerStage: args["centerStage"] as? Bool ?? false,
        deskView: args["deskView"] as? Bool ?? false,
        deskViewTiltDeg: args["deskViewTiltDeg"] as? Double ?? 28.0,
        superResolution4k: args["superResolution4k"] as? Bool ?? false,
        mirrorHorizontal: args["mirrorHorizontal"] as? Bool ?? false
      )
      frameProcessor.updateEffects(next)
      result(true)

    case "setDiagnosticTestPattern":
      let enabled = (call.arguments as? Bool) ?? false
      setDiagnosticPattern(enabled: enabled)
      result(true)

    case "startBleProximity":
      if let bytes = (call.arguments as? FlutterStandardTypedData)?.data {
        bleManager?.start(initialEndpointPayload: bytes)
      }
      result(true)

    case "updateMenuBarStatus":
      if let args = call.arguments as? [String: Any] {
        let label = args["summary"] as? String ?? "LensBridge Standby"
        let isStreaming = args["isStreaming"] as? Bool ?? false
        updateMenuBarDisplay(summary: label, isStreaming: isStreaming)
      }
      result(true)

    case "setCompactWindowMode":
      let compact = (call.arguments as? Bool) ?? false
      applyWindowLayout(compact: compact)
      result(true)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Native AppKit macOS Menu Bar Status Item

  private func setupMenuBarStatusItem() {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    if let button = item.button {
      button.image = NSImage(
        systemSymbolName: "video.fill",
        accessibilityDescription: "LensBridge Continuity Camera"
      )
      button.imagePosition = .imageLeading
      button.title = ""
    }

    let menu = NSMenu()
    let summary = NSMenuItem(title: "LensBridge · Standby", action: nil, keyEquivalent: "")
    summary.isEnabled = false
    menu.addItem(summary)
    self.statusSummaryMenuItem = summary
    menu.addItem(.separator())

    let openStudio = NSMenuItem(
      title: "Open LensBridge Studio",
      action: #selector(handleMenuOpenStudio),
      keyEquivalent: "1"
    )
    openStudio.target = self
    menu.addItem(openStudio)

    let openPopover = NSMenuItem(
      title: "Compact Menu Bar Controls",
      action: #selector(handleMenuCompactControls),
      keyEquivalent: "2"
    )
    openPopover.target = self
    menu.addItem(openPopover)

    let openPairing = NSMenuItem(
      title: "Pair Android Phone…",
      action: #selector(handleMenuPairPhone),
      keyEquivalent: "p"
    )
    openPairing.target = self
    menu.addItem(openPairing)

    menu.addItem(.separator())
    let quitItem = NSMenuItem(
      title: "Quit LensBridge",
      action: #selector(handleMenuQuit),
      keyEquivalent: "q"
    )
    quitItem.target = self
    menu.addItem(quitItem)

    item.menu = menu
    self.statusItem = item
  }

  private func updateMenuBarDisplay(summary: String, isStreaming: Bool) {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.statusSummaryMenuItem?.title = summary
      if let button = self.statusItem?.button {
        let symbolName = isStreaming ? "video.badge.checkmark" : "video.fill"
        button.image = NSImage(
          systemSymbolName: symbolName,
          accessibilityDescription: summary
        )
        button.title = isStreaming ? " Live" : ""
      }
    }
  }

  private func applyWindowLayout(compact: Bool) {
    DispatchQueue.main.async { [weak self] in
      guard let win = self?.hostWindow ?? NSApp.windows.first else { return }
      let targetSize = compact ? NSSize(width: 440, height: 640) : NSSize(width: 1020, height: 700)
      var frame = win.frame
      let dy = targetSize.height - frame.size.height
      frame.origin.y -= dy
      frame.size = targetSize
      win.setFrame(frame, display: true, animate: true)
      win.level = compact ? .floating : .normal
      win.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
    }
  }

  @objc private func handleMenuOpenStudio() {
    applyWindowLayout(compact: false)
    methodChannel?.invokeMethod("onMenuBarNavigate", arguments: "/")
  }

  @objc private func handleMenuCompactControls() {
    applyWindowLayout(compact: true)
    methodChannel?.invokeMethod("onMenuBarNavigate", arguments: "/popover")
  }

  @objc private func handleMenuPairPhone() {
    applyWindowLayout(compact: false)
    methodChannel?.invokeMethod("onMenuBarNavigate", arguments: "/pairing")
  }

  @objc private func handleMenuQuit() {
    NSApp.terminate(nil)
  }

  private func refreshExtensionPresenceStatus() {
    if cmioConnector.isCameraDeviceRegistered() {
      extensionStatus = "active"
      return
    }
    let embeddedPath =
      Bundle.main.bundleURL
      .appendingPathComponent("Contents/Library/SystemExtensions")
      .appendingPathComponent("\(Self.cameraExtensionBundleId).systemextension")
      .path
    let hasProvisioningProfile = FileManager.default.fileExists(
      atPath: Bundle.main.bundleURL.appendingPathComponent("Contents/embedded.provisionprofile").path
    )
    if !FileManager.default.fileExists(atPath: embeddedPath) {
      extensionStatus = "not_bundled"
    } else if !Bundle.main.bundlePath.hasPrefix("/Applications/") {
      if extensionStatus == "checking" {
        extensionStatus = "ready_needs_applications_install"
      }
    } else if !hasProvisioningProfile {
      extensionStatus = "needs_provisioning_profile"
    } else if extensionStatus == "checking" {
      extensionStatus = "bundled_ready"
    }
  }

  private func activateCameraExtension(result: FlutterResult?) {
    guard Bundle.main.bundlePath.hasPrefix("/Applications/") else {
      extensionStatus = "requires_applications_folder"
      result?([
        "status": extensionStatus,
        "message":
          "macOS requires LensBridge.app to live in /Applications before activating CameraExtension. Run scripts/install_sysext.sh or move LensBridge.app to /Applications.",
      ])
      return
    }
    let hasProvisioningProfile = FileManager.default.fileExists(
      atPath: Bundle.main.bundleURL.appendingPathComponent("Contents/embedded.provisionprofile").path
    )
    if !hasProvisioningProfile {
      extensionStatus = "needs_provisioning_profile"
      result?([
        "status": extensionStatus,
        "message":
          "LensBridge.app was built without a System Extension provisioning profile (Debug fallback). Sign in to Xcode -> Settings -> Accounts (Team A94Y64M4JL) and run scripts/install_sysext.sh Release so macOS allows LensBridge Camera to register.",
      ])
      return
    }
    pendingActivationResult = result
    let req = OSSystemExtensionRequest.activationRequest(
      forExtensionWithIdentifier: Self.cameraExtensionBundleId,
      queue: .main
    )
    req.delegate = self
    OSSystemExtensionManager.shared.submitRequest(req)
  }

  // MARK: - OSSystemExtensionRequestDelegate

  func request(
    _ request: OSSystemExtensionRequest,
    actionForReplacingExtension existing: OSSystemExtensionProperties,
    withExtension ext: OSSystemExtensionProperties
  ) -> OSSystemExtensionRequest.ReplacementAction {
    .replace
  }

  func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
    extensionStatus = "awaiting_user_approval"
    methodChannel?.invokeMethod("onExtensionStatusChanged", arguments: extensionStatus)
    if let cb = pendingActivationResult {
      pendingActivationResult = nil
      cb([
        "status": extensionStatus,
        "message":
          "Approve LensBridge in System Settings -> General -> Login Items & Extensions -> Camera Extensions.",
      ])
    }
  }

  func request(
    _ request: OSSystemExtensionRequest,
    didFinishWithResult result: OSSystemExtensionRequest.Result
  ) {
    extensionStatus = (result == .completed) ? "active" : "will_complete_after_reboot"
    cmioConnector.start()
    methodChannel?.invokeMethod("onExtensionStatusChanged", arguments: extensionStatus)
    if let cb = pendingActivationResult {
      pendingActivationResult = nil
      cb(["status": extensionStatus, "message": "LensBridge Camera Extension is active."])
    }
  }

  func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
    extensionStatus = "error"
    methodChannel?.invokeMethod("onExtensionStatusChanged", arguments: extensionStatus)
    let nsErr = error as NSError
    let friendlyMsg: String
    if nsErr.domain == OSSystemExtensionErrorDomain && nsErr.code == OSSystemExtensionError.missingEntitlement.rawValue {
      friendlyMsg =
        "Missing System Extension entitlement/provisioning profile. Sign in to Xcode (Team A94Y64M4JL) and rebuild via scripts/install_sysext.sh Release."
    } else {
      friendlyMsg = error.localizedDescription
    }
    if let cb = pendingActivationResult {
      pendingActivationResult = nil
      cb(["status": "error", "message": friendlyMsg])
    }
  }

  // MARK: - 1-Click CoreAudio HAL Virtual Microphone Installer

  private func installVirtualMicDriverWithAdminPrompt(result: @escaping FlutterResult) {
    guard
      let bundledDriverUrl = Bundle.main.resourceURL?.appendingPathComponent(
        "LensBridgeAudio.driver"
      ),
      FileManager.default.fileExists(atPath: bundledDriverUrl.path)
    else {
      result([
        "installed": false,
        "message": "Bundled LensBridgeAudio.driver not found in Resources.",
      ])
      return
    }

    let escapedSrc = bundledDriverUrl.path.replacingOccurrences(of: "'", with: "'\\''")
    let shellCmd =
      "rm -rf '/Library/Audio/Plug-Ins/HAL/LensBridgeAudio.driver' && "
      + "ditto '\(escapedSrc)' '/Library/Audio/Plug-Ins/HAL/LensBridgeAudio.driver' && "
      + "chown -R root:wheel '/Library/Audio/Plug-Ins/HAL/LensBridgeAudio.driver' && "
      // Restart coreaudiod so it loads the plug-in: via launchd first; plain SIGTERM (launchd
      // restarts it) where SIP refuses the kickstart. Never SIGKILL the audio server.
      + "(launchctl kickstart -k system/com.apple.audio.coreaudiod || killall coreaudiod || true)"
    let appleScriptSource =
      "do shell script \"\(shellCmd.replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"

    DispatchQueue.global(qos: .userInitiated).async {
      var errDict: NSDictionary?
      let script = NSAppleScript(source: appleScriptSource)
      _ = script?.executeAndReturnError(&errDict)
      let ok =
        errDict == nil && FileManager.default.fileExists(atPath: Self.installedAudioHalPath)
      let msg =
        (errDict?[NSAppleScript.errorMessage] as? String)
        ?? (ok ? "LensBridge Microphone installed." : "Administrator prompt cancelled.")
      DispatchQueue.main.async {
        result(["installed": ok, "message": msg])
      }
    }
  }

  private func setDiagnosticPattern(enabled: Bool) {
    diagnosticTimer?.cancel()
    diagnosticTimer = nil
    guard enabled else { return }

    let timer = DispatchSource.makeTimerSource(
      queue: DispatchQueue.global(qos: .userInteractive)
    )
    timer.schedule(deadline: .now(), repeating: .milliseconds(33))
    timer.setEventHandler { [weak self] in
      guard let self else { return }
      self.diagnosticTick &+= 1
      if let raw = PreviewTextureBridge.makeDiagnosticTestFrame(tick: self.diagnosticTick) {
        let processed = self.frameProcessor.processFrame(
          raw,
          rotationQuadrant: 0,
          wireMirror: false
        )
        self.previewBridge?.publishFrame(processed)
        self.cmioConnector.enqueueFrame(processed, hostPtsNs: 0)
      }
    }
    diagnosticTimer = timer
    timer.resume()
  }

  static func discoverLocalIpv4Addresses() -> [String] {
    var scored: [(priority: Int, ip: String)] = []
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else {
      return ["127.0.0.1"]
    }
    defer { freeifaddrs(ifaddr) }

    var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
    while let iface = cursor?.pointee {
      defer { cursor = iface.ifa_next }
      guard let sa = iface.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
      let flags = Int32(iface.ifa_flags)
      guard (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0 else { continue }
      let name = String(cString: iface.ifa_name)
      guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
      var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      if getnameinfo(
        sa,
        socklen_t(sa.pointee.sa_len),
        &host,
        socklen_t(host.count),
        nil,
        0,
        NI_NUMERICHOST
      ) == 0 {
        let ip = String(cString: host)
        // Skip loopback and RFC 3927 link-local (169.254.x.x) addresses.
        if ip.hasPrefix("127.") || ip.hasPrefix("169.254.") {
          continue
        }
        if !scored.contains(where: { $0.ip == ip }) {
          let priority: Int
          if name == "en0" {
            priority = 0
          } else if name.hasPrefix("en") {
            priority = 1
          } else {
            priority = 2
          }
          scored.append((priority, ip))
        }
      }
    }
    scored.sort { $0.priority < $1.priority }
    let results = scored.map { $0.ip }
    return results.isEmpty ? ["127.0.0.1"] : results
  }
}
