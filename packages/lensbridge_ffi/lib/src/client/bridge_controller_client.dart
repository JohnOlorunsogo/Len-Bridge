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
  Future<String> pairFromQr({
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
  Future<String> pairFromQr({
    required String qrUri,
    required String androidDeviceName,
  }) => rust_api.pairAndroidFromQr(
    qrUri: qrUri,
    androidDeviceName: androidDeviceName,
  );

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
}

/// Deterministic in-memory [BridgeControllerClient] for fast widget & WCAG tests.
class FakeBridgeControllerClient implements BridgeControllerClient {
  /// Creates a [FakeBridgeControllerClient] with optional initial [snapshot].
  FakeBridgeControllerClient({TelemetrySnapshot? snapshot})
    : _snapshot =
          snapshot ??
          const TelemetrySnapshot(
            phase: ContinuityPhase.streamingUsb,
            pairedDeviceName: 'Galaxy S24 Ultra',
            transport: ConnectionTransport.usbAoa,
            cmioConsumerCount: 1,
            bitrateKbps: 14200,
            encodedFps: 60.0,
            rttMs: 1.8,
            batteryPercent: 92,
            isCharging: true,
          );

  TelemetrySnapshot _snapshot;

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
  Future<String> pairFromQr({
    required String qrUri,
    required String androidDeviceName,
  }) async {
    _snapshot = _snapshot.copyWith(
      phase: ContinuityPhase.armed,
      pairedDeviceName: androidDeviceName,
      transport: ConnectionTransport.wifi5Ghz,
    );
    return 'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB';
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
  void setCompanionPreviewOpen({required bool isOpen}) {}

  @override
  void reportStationaryMount({required bool mounted}) {
    _snapshot = _snapshot.copyWith(stationaryMountActive: mounted);
  }
}
