import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:logging/logging.dart';

import '../models/bridge_models.dart';
import '../rust/api.dart' as rust_api;
import '../rust/frb_generated.dart';

/// Immutable QR pairing ticket returned by [BridgeControllerClient].
class QrPairingTicket {
  /// Creates an immutable [QrPairingTicket].
  const QrPairingTicket({
    required this.qrUri,
    required this.hostFingerprint,
    required this.controlPort,
    required this.expiresUnixSec,
  });

  /// Full `lensbridge://pair?d=...` URI encoded into the QR matrix.
  final String qrUri;

  /// 8-character SHA-256 fingerprint of the macOS static X25519 key.
  final String hostFingerprint;

  /// TCP control port bound on the macOS host.
  final int controlPort;

  /// Unix epoch expiration timestamp (seconds).
  final int expiresUnixSec;
}

/// What Android pins after a successful QR pairing.
class QrPairingResult {
  /// Creates an immutable [QrPairingResult].
  const QrPairingResult({
    required this.hostPublicKeyB64,
    required this.hostFingerprint,
    required this.hostIp,
    required this.controlPort,
    required this.hostName,
  });

  /// macOS static X25519 public key (base64url).
  final String hostPublicKeyB64;

  /// 8-character SHA-256 fingerprint, identical to the one the Mac displays.
  final String hostFingerprint;

  /// The QR candidate IP that actually accepted the connection.
  final String hostIp;

  /// macOS TCP control port.
  final int controlPort;

  /// macOS host name.
  final String hostName;
}

/// Immutable node identity keys returned during initialization.
class NodeIdentityBundle {
  /// Creates an immutable [NodeIdentityBundle].
  const NodeIdentityBundle({
    required this.privateKeyB64,
    required this.publicKeyB64,
    required this.publicFingerprint,
    required this.controlPort,
    required this.mediaUdpPort,
  });

  /// Base64URL-encoded 32-byte X25519 static private key (persist in Keychain).
  final String privateKeyB64;

  /// Base64URL-encoded 32-byte X25519 static public key.
  final String publicKeyB64;

  /// Short 8-hex-character SHA-256 fingerprint.
  final String publicFingerprint;

  /// Bound TCP control port.
  final int controlPort;

  /// Bound UDP media port.
  final int mediaUdpPort;
}

/// Discovered USB, ADB, BLE, or Bonjour peer summary.
class DiscoveredPeer {
  /// Creates an immutable [DiscoveredPeer].
  const DiscoveredPeer({
    required this.deviceId,
    required this.displayName,
    required this.transport,
    required this.endpoint,
  });

  /// Unique device serial or key fingerprint.
  final String deviceId;

  /// User-facing phone or Mac name.
  final String displayName;

  /// Transport summary (`USB AOA 2.0`, `USB ADB Direct`, `Wi-Fi 5 GHz`).
  final String transport;

  /// Connection endpoint descriptor.
  final String endpoint;
}

/// Immutable hardware command drained on Android and forwarded to
/// `CameraEncoderPipeline.kt`.
class AndroidHardwareCommand {
  /// Creates an immutable [AndroidHardwareCommand].
  const AndroidHardwareCommand({
    required this.commandType,
    this.width = 1920,
    this.height = 1080,
    this.fps = 60,
    this.bitrateKbps = 12000,
    this.useHevc = true,
    this.lensId = '0',
    this.zoomRatio = 1.0,
    this.evOffset = 0.0,
    this.flagEnabled = true,
  });

  /// Command identifier (`start_stream`, `stop_stream`, `set_lens`, etc.).
  final String commandType;

  /// Requested capture width.
  final int width;

  /// Requested capture height.
  final int height;

  /// Requested target frame rate.
  final int fps;

  /// Requested encoder bitrate in kbps.
  final int bitrateKbps;

  /// True for HEVC (`video/hevc`), false for AVC (`video/avc`).
  final bool useHevc;

  /// Camera2 camera ID.
  final String lensId;

  /// Optical/digital zoom multiplier.
  final double zoomRatio;

  /// Exposure EV compensation.
  final double evOffset;

  /// Generic boolean flag (`enableAudio`, `torch`, `oledBlackout`).
  final bool flagEnabled;

  /// Serializes into a MethodChannel argument map for `MainActivity.kt`.
  Map<String, Object> toChannelMap() => <String, Object>{
    'commandType': commandType,
    'width': width,
    'height': height,
    'fps': fps,
    'bitrateKbps': bitrateKbps,
    'useHevc': useHevc,
    'lensId': lensId,
    'zoomRatio': zoomRatio,
    'evOffset': evOffset,
    'flagEnabled': flagEnabled,
  };
}

/// Abstract control-plane interface decoupling UI/Riverpod providers from raw FFI.
abstract interface class BridgeControllerClient {
  /// Verifies FFI bridge liveness.
  String healthCheck();

  /// Initializes local node keys and optional macOS TCP/UDP/mDNS listeners.
  Future<NodeIdentityBundle> initNode({
    required String deviceName,
    String? persistedPrivB64,
    String? persistedPubB64,
    required bool startHostListeners,
  });

  /// Creates a 5-minute `Noise_XXpsk3` QR pairing ticket on macOS.
  QrPairingTicket createQrTicket(List<String> candidateIps);

  /// Pairs Android to macOS using a scanned `lensbridge://pair?d=...` QR URI.
  Future<QrPairingResult> pairFromQr({
    required String qrUri,
    required String androidDeviceName,
  });

  /// Reconnects Android to a pinned macOS host in 1-RTT (`Noise_IK`).
  Future<String> connectPinnedHost({
    required String hostIp,
    required int controlPort,
    required String hostPubB64,
    required String androidDeviceName,
  });

  /// Reads the latest Continuity session & hardware telemetry snapshot.
  TelemetrySnapshot readTelemetry();

  /// Scans attached Android USB / ADB devices.
  Future<List<DiscoveredPeer>> scanUsbAndAdbDevices();

  /// Selects an optical lens (`0.5x`, `1x`, `2x`, `3x`).
  void selectLens(CameraLensInfo lens);

  /// Sets smooth zoom multiplier (`0.5 .. 10.0`).
  void setZoomRatio(double ratio);

  /// Sets exposure compensation EV (`-2.0 .. +2.0`).
  void setExposureEv(double evOffset);

  /// Toggles rear LED torch.
  void setTorchEnabled({required bool enabled});

  /// Toggles Continuity Desk View (`0.5x` ultra-wide homography warp).
  void setDeskView({required bool enabled, double tiltDeg = 28.0});

  /// Toggles Android `#000000` OLED Blackout Dock mode.
  void setOledBlackout({required bool enabled});

  /// Notifies demand governor whether Companion Studio live preview is visible.
  void setCompanionPreviewOpen({required bool isOpen});

  /// Updates Android stationary landscape lid-mount detection state.
  void reportStationaryMount({required bool mounted});

  /// Updates Android battery percentage, charging state, and thermal level.
  void reportThermalAndBattery({
    required int batteryPercent,
    required bool isCharging,
    required int thermalLevel,
  });

  /// Drains pending camera/encoder commands received from macOS.
  List<AndroidHardwareCommand> drainHardwareCommands();

  /// Builds a compact (`<= 180B`) BLE GATT proximity bootstrap payload.
  Uint8List buildBleProximityPayload({
    required List<String> candidateIps,
    required bool mounted,
  });

  /// macOS: hands Rust a phone's BLE proximity record. Returns whether it came
  /// from a trusted phone (and so updated the stationary-mount state).
  bool ingestBleProximityPayload(Uint8List payload);

  /// macOS: sets the phone static keys allowed to reconnect with Noise_IK.
  void setTrustedPeerKeys(List<String> keysB64);

  /// Android: publishes this phone's real lenses to the Mac (re-sent on every
  /// reconnect).
  void reportCapabilities({
    required String manufacturer,
    required String model,
    required int sdkInt,
    required List<CameraLensInfo> lenses,
  });

  /// macOS: the lenses the connected phone reported (empty until it does).
  List<CameraLensInfo> readPeerLenses();

  /// macOS: trusted phone keys to persist (QR pairing adds to them), or `null`
  /// if [setTrustedPeerKeys] was never called.
  List<String>? getTrustedPeerKeys();
}

/// Production [BridgeControllerClient] backed by `lensbridge-ffi` via FRB v2.13.
class RustBridgeControllerClient implements BridgeControllerClient {
  /// Creates a [RustBridgeControllerClient].
  RustBridgeControllerClient();

  static final Logger _log = Logger('RustBridgeControllerClient');
  static bool _initialized = false;

  /// Initializes `LensBridgeRustLib` once per process, supporting explicit
  /// `dylibPath` during host `flutter test` runs or process-linked symbols when
  /// statically linked into `LensBridge.app`.
  static Future<void> ensureInitialized({String? dylibPath}) async {
    if (_initialized) {
      return;
    }
    ExternalLibrary? extLib;
    if (dylibPath != null && File(dylibPath).existsSync()) {
      extLib = ExternalLibrary.open(dylibPath);
    } else if (Platform.isMacOS) {
      extLib = ExternalLibrary.process(iKnowHowToUseIt: true);
    }
    await LensBridgeRustLib.init(externalLibrary: extLib);
    _initialized = true;
    _log.info(
      'Initialized LensBridgeRustLib (${rust_api.lensbridgeHealthCheck()})',
    );
  }

  @override
  String healthCheck() => rust_api.lensbridgeHealthCheck();

  @override
  Future<NodeIdentityBundle> initNode({
    required String deviceName,
    String? persistedPrivB64,
    String? persistedPubB64,
    required bool startHostListeners,
  }) async {
    final res = await rust_api.initBridgeNode(
      deviceName: deviceName,
      persistedPrivB64: persistedPrivB64,
      persistedPubB64: persistedPubB64,
      startHostListeners: startHostListeners,
    );
    return NodeIdentityBundle(
      privateKeyB64: res.privateKeyB64,
      publicKeyB64: res.publicKeyB64,
      publicFingerprint: res.publicFingerprint,
      controlPort: res.controlPort,
      mediaUdpPort: res.mediaUdpPort,
    );
  }

  @override
  QrPairingTicket createQrTicket(List<String> candidateIps) {
    final ticket = rust_api.createQrPairingTicket(candidateIps: candidateIps);
    return QrPairingTicket(
      qrUri: ticket.qrUri,
      hostFingerprint: ticket.hostFingerprint,
      controlPort: ticket.controlPort,
      expiresUnixSec: ticket.expiresUnixSec.toInt(),
    );
  }

  @override
  Future<QrPairingResult> pairFromQr({
    required String qrUri,
    required String androidDeviceName,
  }) async {
    final r = await rust_api.pairAndroidFromQr(
      qrUri: qrUri,
      androidDeviceName: androidDeviceName,
    );
    return QrPairingResult(
      hostPublicKeyB64: r.hostPublicKeyB64,
      hostFingerprint: r.hostFingerprint,
      hostIp: r.hostIp,
      controlPort: r.controlPort,
      hostName: r.hostName,
    );
  }

  @override
  Future<String> connectPinnedHost({
    required String hostIp,
    required int controlPort,
    required String hostPubB64,
    required String androidDeviceName,
  }) => rust_api.connectPairedHost(
    hostIp: hostIp,
    controlPort: controlPort,
    hostPubB64: hostPubB64,
    androidDeviceName: androidDeviceName,
  );

  @override
  TelemetrySnapshot readTelemetry() {
    final s = rust_api.getSessionStatus();
    return TelemetrySnapshot(
      phase: ContinuityPhase.fromWire(s.phase),
      pairedDeviceName: s.pairedDeviceName,
      transport: ConnectionTransport.fromLabel(s.activeTransport),
      cmioConsumerCount: s.cmioConsumerCount,
      requestedWidth: s.requestedWidth,
      requestedHeight: s.requestedHeight,
      requestedFps: s.requestedFps,
      bitrateKbps: s.bitrateKbps,
      encodedFps: s.encodedFps,
      receivedFps: s.receivedFps,
      rttMs: s.rttUs / 1000.0,
      packetLossPercent: s.packetLossPpm / 10000.0,
      batteryPercent: s.batteryPercent,
      isCharging: s.isCharging,
      thermalState: s.thermalState,
      activeLensId: s.activeLensId,
      activeZoomRatio: s.activeZoomRatio,
      exposureEv: s.exposureEv,
      torchEnabled: s.torchEnabled,
      deskViewEnabled: s.deskViewEnabled,
      oledBlackoutEnabled: s.oledBlackoutEnabled,
      stationaryMountActive: s.stationaryMountActive,
    );
  }

  @override
  Future<List<DiscoveredPeer>> scanUsbAndAdbDevices() async {
    final list = await rust_api.scanUsbAndAdbDevices();
    return list
        .map(
          (p) => DiscoveredPeer(
            deviceId: p.deviceId,
            displayName: p.displayName,
            transport: p.transport,
            endpoint: p.endpoint,
          ),
        )
        .toList(growable: false);
  }

  @override
  void selectLens(CameraLensInfo lens) {
    rust_api.setCameraLens(lensId: lens.lensId, zoomRatio: lens.zoomRatio);
  }

  @override
  void setZoomRatio(double ratio) {
    rust_api.setCameraZoomRatio(zoomRatio: ratio);
  }

  @override
  void setExposureEv(double evOffset) {
    rust_api.setExposureEv(evOffset: evOffset);
  }

  @override
  void setTorchEnabled({required bool enabled}) {
    rust_api.setTorchEnabled(enabled: enabled);
  }

  @override
  void setDeskView({required bool enabled, double tiltDeg = 28.0}) {
    rust_api.setDeskViewEnabled(enabled: enabled, tiltDeg: tiltDeg);
  }

  @override
  void setOledBlackout({required bool enabled}) {
    rust_api.setOledBlackoutEnabled(enabled: enabled);
  }

  @override
  void setCompanionPreviewOpen({required bool isOpen}) {
    rust_api.setCompanionPreviewOpen(isOpen: isOpen);
  }

  @override
  void reportStationaryMount({required bool mounted}) {
    rust_api.reportAndroidStationaryMount(mounted: mounted);
  }

  @override
  void reportThermalAndBattery({
    required int batteryPercent,
    required bool isCharging,
    required int thermalLevel,
  }) {
    rust_api.reportAndroidThermalAndBattery(
      batteryPercent: batteryPercent,
      isCharging: isCharging,
      thermalLevel: thermalLevel,
    );
  }

  @override
  List<AndroidHardwareCommand> drainHardwareCommands() => rust_api
      .drainAndroidHardwareCommands()
      .map(
        (c) => AndroidHardwareCommand(
          commandType: c.commandType,
          width: c.width,
          height: c.height,
          fps: c.fps,
          bitrateKbps: c.bitrateKbps,
          useHevc: c.useHevc,
          lensId: c.lensId,
          zoomRatio: c.zoomRatio,
          evOffset: c.evOffset,
          flagEnabled: c.flagEnabled,
        ),
      )
      .toList(growable: false);

  @override
  Uint8List buildBleProximityPayload({
    required List<String> candidateIps,
    required bool mounted,
  }) => rust_api.buildBleProximityPayload(
    candidateIps: candidateIps,
    mounted: mounted,
  );

  @override
  bool ingestBleProximityPayload(Uint8List payload) =>
      rust_api.ingestBleProximityPayload(payload: payload);

  @override
  void setTrustedPeerKeys(List<String> keysB64) =>
      rust_api.setTrustedPeerKeys(keysB64: keysB64);

  @override
  List<String>? getTrustedPeerKeys() => rust_api.getTrustedPeerKeys();

  @override
  void reportCapabilities({
    required String manufacturer,
    required String model,
    required int sdkInt,
    required List<CameraLensInfo> lenses,
  }) => rust_api.reportAndroidCapabilities(
    manufacturer: manufacturer,
    model: model,
    androidSdkInt: sdkInt,
    lenses: lenses
        .map(
          (l) => rust_api.FfiLensCapability(
            lensId: l.lensId,
            label: l.label,
            zoomRatio: l.zoomRatio,
            isUltraWide: l.isUltraWide,
            isTelephoto: l.isTelephoto,
            supports60Fps: l.supports60Fps,
          ),
        )
        .toList(growable: false),
  );

  @override
  List<CameraLensInfo> readPeerLenses() => rust_api
      .getPeerLensCapabilities()
      .map(
        (l) => CameraLensInfo(
          lensId: l.lensId,
          label: l.label,
          zoomRatio: l.zoomRatio,
          isUltraWide: l.isUltraWide,
          isTelephoto: l.isTelephoto,
          supports60Fps: l.supports60Fps,
        ),
      )
      .toList(growable: false);
}

/// Deterministic in-memory [BridgeControllerClient] for fast widget & WCAG tests.
class FakeBridgeControllerClient implements BridgeControllerClient {
  /// Creates a [FakeBridgeControllerClient] with optional initial [snapshot].
  FakeBridgeControllerClient({
    TelemetrySnapshot? snapshot,
    QrPairingResult? pairingResult,
  }) : _pairingResult =
           pairingResult ??
           const QrPairingResult(
             hostPublicKeyB64: 'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB',
             hostFingerprint: 'a1b2c3d4',
             hostIp: '192.168.1.42',
             controlPort: 55501,
             hostName: 'MacBook Studio',
           ),
       _snapshot =
          snapshot ??
          const TelemetrySnapshot(
            phase: ContinuityPhase.streamingUsb,
            pairedDeviceName: 'Galaxy S24 Ultra',
            transport: ConnectionTransport.usbAoa,
            cmioConsumerCount: 1,
            bitrateKbps: 14200,
            encodedFps: 60.0,
            receivedFps: 60.0,
            rttMs: 1.8,
            batteryPercent: 92,
            isCharging: true,
          );

  TelemetrySnapshot _snapshot;
  final QrPairingResult _pairingResult;

  @override
  String healthCheck() => 'fake-bridge-ready';

  @override
  Future<NodeIdentityBundle> initNode({
    required String deviceName,
    String? persistedPrivB64,
    String? persistedPubB64,
    required bool startHostListeners,
  }) async => const NodeIdentityBundle(
    privateKeyB64: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
    publicKeyB64: 'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB',
    publicFingerprint: 'a1b2c3d4',
    controlPort: 55501,
    mediaUdpPort: 55502,
  );

  @override
  QrPairingTicket createQrTicket(List<String> candidateIps) =>
      const QrPairingTicket(
        qrUri: 'lensbridge://pair?d=eyJ2ZXJzaW9uIjoxfQ',
        hostFingerprint: 'a1b2c3d4',
        controlPort: 55501,
        expiresUnixSec: 2000000000,
      );

  @override
  Future<QrPairingResult> pairFromQr({
    required String qrUri,
    required String androidDeviceName,
  }) async {
    _snapshot = _snapshot.copyWith(
      phase: ContinuityPhase.armed,
      pairedDeviceName: androidDeviceName,
      transport: ConnectionTransport.wifi5Ghz,
    );
    return _pairingResult;
  }

  @override
  Future<String> connectPinnedHost({
    required String hostIp,
    required int controlPort,
    required String hostPubB64,
    required String androidDeviceName,
  }) async => 'MacBook Pro';

  @override
  TelemetrySnapshot readTelemetry() => _snapshot;

  @override
  Future<List<DiscoveredPeer>> scanUsbAndAdbDevices() async =>
      const <DiscoveredPeer>[
        DiscoveredPeer(
          deviceId: 'R58N123',
          displayName: 'Samsung Galaxy S24',
          transport: 'USB AOA 2.0',
          endpoint: 'usb:04e8:6860',
        ),
        DiscoveredPeer(
          deviceId: '9a8b7c',
          displayName: 'Redmi Note 13 Pro',
          transport: 'USB (Xiaomi / Redmi)',
          endpoint: 'usb:2717:ff40',
        ),
      ];

  @override
  void selectLens(CameraLensInfo lens) {
    _snapshot = _snapshot.copyWith(
      activeLensId: lens.lensId,
      activeZoomRatio: lens.zoomRatio,
    );
  }

  @override
  void setZoomRatio(double ratio) {
    _snapshot = _snapshot.copyWith(activeZoomRatio: ratio);
  }

  @override
  void setExposureEv(double evOffset) {
    _snapshot = _snapshot.copyWith(exposureEv: evOffset);
  }

  @override
  void setTorchEnabled({required bool enabled}) {
    _snapshot = _snapshot.copyWith(torchEnabled: enabled);
  }

  @override
  void setDeskView({required bool enabled, double tiltDeg = 28.0}) {
    _snapshot = _snapshot.copyWith(
      deskViewEnabled: enabled,
      activeZoomRatio: enabled ? 0.5 : 1.0,
    );
  }

  @override
  void setOledBlackout({required bool enabled}) {
    _snapshot = _snapshot.copyWith(oledBlackoutEnabled: enabled);
  }

  @override
  void setCompanionPreviewOpen({required bool isOpen}) =>
      previewOpenCalls.add(isOpen);

  /// Every [setCompanionPreviewOpen] value, in order (for tests).
  final List<bool> previewOpenCalls = <bool>[];

  @override
  void reportStationaryMount({required bool mounted}) {
    _snapshot = _snapshot.copyWith(stationaryMountActive: mounted);
  }

  /// Queued commands simulated during Android widget tests.
  final List<AndroidHardwareCommand> simulatedCommands =
      <AndroidHardwareCommand>[];

  @override
  void reportThermalAndBattery({
    required int batteryPercent,
    required bool isCharging,
    required int thermalLevel,
  }) {
    _snapshot = _snapshot.copyWith(
      batteryPercent: batteryPercent,
      isCharging: isCharging,
    );
  }

  @override
  List<AndroidHardwareCommand> drainHardwareCommands() {
    if (simulatedCommands.isEmpty) {
      return const <AndroidHardwareCommand>[];
    }
    final copy = List<AndroidHardwareCommand>.of(simulatedCommands);
    simulatedCommands.clear();
    return copy;
  }

  @override
  Uint8List buildBleProximityPayload({
    required List<String> candidateIps,
    required bool mounted,
  }) =>
      Uint8List.fromList(const <int>[0x7B, 0x22, 0x76, 0x22, 0x3A, 0x31, 0x7D]);

  /// Records passed to [ingestBleProximityPayload] (macOS side, for tests).
  final List<Uint8List> ingestedBleProximityPayloads = <Uint8List>[];

  @override
  bool ingestBleProximityPayload(Uint8List payload) {
    ingestedBleProximityPayloads.add(payload);
    return true;
  }

  List<String>? _trustedPeerKeys;

  @override
  void setTrustedPeerKeys(List<String> keysB64) =>
      _trustedPeerKeys = List<String>.of(keysB64);

  @override
  List<String>? getTrustedPeerKeys() => _trustedPeerKeys;

  /// Lenses passed to [reportCapabilities] (Android side, for tests).
  List<CameraLensInfo> reportedLenses = const <CameraLensInfo>[];

  /// What [readPeerLenses] returns (macOS side, for tests).
  List<CameraLensInfo> peerLenses = const <CameraLensInfo>[];

  @override
  void reportCapabilities({
    required String manufacturer,
    required String model,
    required int sdkInt,
    required List<CameraLensInfo> lenses,
  }) => reportedLenses = List<CameraLensInfo>.of(lenses);

  @override
  List<CameraLensInfo> readPeerLenses() => peerLenses;
}
