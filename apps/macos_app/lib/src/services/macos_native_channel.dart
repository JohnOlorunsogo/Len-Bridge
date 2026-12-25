import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';

/// Immutable snapshot of macOS System Extension & CoreAudio HAL integration.
@immutable
class MacSystemIntegrationStatus {
  /// Creates an immutable [MacSystemIntegrationStatus].
  const MacSystemIntegrationStatus({
    this.cameraExtensionStatus = 'bundled_ready',
    this.virtualMicInstalled = false,
    this.runningFromApplications = false,
    this.localIpv4Addresses = const <String>['127.0.0.1'],
  });

  /// Status of `com.tekskillz.lensbridge.cameraextension`.
  final String cameraExtensionStatus;

  /// Whether `/Library/Audio/Plug-Ins/HAL/LensBridgeAudio.driver` is installed.
  final bool virtualMicInstalled;

  /// Whether `LensBridge.app` is running from `/Applications`.
  final bool runningFromApplications;

  /// Active LAN/USB-NCM IPv4 addresses discovered on this Mac.
  final List<String> localIpv4Addresses;

  /// True when `sysextd` reports the Camera Extension is active.
  bool get isCameraExtensionActive => cameraExtensionStatus == 'active';

  /// Human-readable status summary for onboarding cards.
  String get extensionStatusLabel => switch (cameraExtensionStatus) {
    'active' => 'On, and visible to video apps',
    'awaiting_user_approval' => 'Waiting for your approval in System Settings',
    'will_complete_after_reboot' => 'Turns on after you restart the Mac',
    'needs_provisioning_profile' =>
      'Needs the team A94Y64M4JL provisioning profile. '
          'Run install_sysext.sh Release',
    'requires_applications_folder' || 'ready_needs_applications_install' =>
      'Move LensBridge to Applications first',
    'not_bundled' => 'Missing from this build',
    'error' => "Couldn't turn on. See the message above",
    _ => 'Ready to turn on',
  };

  /// Returns a copy with selected fields updated.
  MacSystemIntegrationStatus copyWith({
    String? cameraExtensionStatus,
    bool? virtualMicInstalled,
    bool? runningFromApplications,
    List<String>? localIpv4Addresses,
  }) => MacSystemIntegrationStatus(
    cameraExtensionStatus: cameraExtensionStatus ?? this.cameraExtensionStatus,
    virtualMicInstalled: virtualMicInstalled ?? this.virtualMicInstalled,
    runningFromApplications:
        runningFromApplications ?? this.runningFromApplications,
    localIpv4Addresses: localIpv4Addresses ?? this.localIpv4Addresses,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MacSystemIntegrationStatus &&
          other.cameraExtensionStatus == cameraExtensionStatus &&
          other.virtualMicInstalled == virtualMicInstalled &&
          other.runningFromApplications == runningFromApplications &&
          listEquals(other.localIpv4Addresses, localIpv4Addresses);

  @override
  int get hashCode => Object.hash(
    cameraExtensionStatus,
    virtualMicInstalled,
    runningFromApplications,
    Object.hashAll(localIpv4Addresses),
  );
}

/// Abstract bridge to `LensBridgeHostCoordinator.swift` native media & menu bar
/// services.
abstract interface class MacNativeHostClient {
  /// Stream of navigation route requests triggered from the macOS Menu Bar.
  Stream<String> get menuBarRoutes;

  /// Stream of asynchronous `OSSystemExtensionManager` status transitions.
  Stream<String> get extensionStatusUpdates;

  /// Proximity records (UTF-8 JSON) read from nearby phones over Bluetooth.
  Stream<String> get bleProximityEndpoints;

  /// Returns the zero-copy `FlutterTexture` ID sharing decoded `IOSurface`s.
  Future<int> getPreviewTextureId();

  /// Queries System Extension, Virtual Mic HAL, and local LAN IPv4 addresses.
  Future<MacSystemIntegrationStatus> getSystemIntegrationStatus();

  /// Submits an `OSSystemExtensionRequest` for `CameraExtension`.
  Future<String> activateCameraExtension();

  /// Opens macOS System Settings -> Login Items & Camera Extensions.
  Future<void> openSystemExtensionSettings();

  /// Runs the 1-click admin-prompt installer for `LensBridgeAudio.driver`.
  Future<(bool installed, String message)> installVirtualMicrophoneDriver();

  /// Pushes updated Continuity ANE/Metal effects to `FrameProcessorPipeline`.
  Future<void> updateContinuityEffects(VideoEffectsConfig config);

  /// Toggles the 30fps `IOSurface` diagnostic studio pattern generator.
  Future<void> setDiagnosticTestPattern({required bool enabled});

  /// Starts CoreBluetooth proximity GATT IP bootstrap advertising/scanning.
  Future<void> startBleProximity(Uint8List payload);

  /// Updates the native AppKit `NSStatusBar` Menu Bar icon and summary text.
  Future<void> updateMenuBarStatus({
    required String summary,
    required bool isStreaming,
  });

  /// Switches the macOS window between full Studio and compact Menu Bar sizing.
  Future<void> setCompactWindowMode({required bool compact});
}

/// Production [MacNativeHostClient] backed by `FlutterMethodChannel`.
class MethodChannelMacNativeHostClient implements MacNativeHostClient {
  /// Creates a [MethodChannelMacNativeHostClient] and registers native
  /// callbacks.
  MethodChannelMacNativeHostClient({MethodChannel? channel})
    : _channel =
          channel ??
          const MethodChannel('com.tekskillz.lensbridge/macos_native') {
    _channel.setMethodCallHandler(_handleIncomingCall);
  }

  final MethodChannel _channel;
  final StreamController<String> _menuRouteCtrl =
      StreamController<String>.broadcast();
  final StreamController<String> _extStatusCtrl =
      StreamController<String>.broadcast();
  final StreamController<String> _bleEndpointCtrl =
      StreamController<String>.broadcast();

  Future<Object?> _handleIncomingCall(MethodCall call) async {
    switch (call.method) {
      case 'onMenuBarNavigate':
        final route = call.arguments as String?;
        if (route != null && route.isNotEmpty) {
          _menuRouteCtrl.add(route);
        }
      case 'onExtensionStatusChanged':
        final status = call.arguments as String?;
        if (status != null && status.isNotEmpty) {
          _extStatusCtrl.add(status);
        }
      case 'onBleProximityEndpoint':
        final json = call.arguments as String?;
        if (json != null && json.isNotEmpty) {
          _bleEndpointCtrl.add(json);
        }
    }
    return null;
  }

  @override
  Stream<String> get menuBarRoutes => _menuRouteCtrl.stream;

  @override
  Stream<String> get extensionStatusUpdates => _extStatusCtrl.stream;

  @override
  Stream<String> get bleProximityEndpoints => _bleEndpointCtrl.stream;

  @override
  Future<int> getPreviewTextureId() async {
    try {
      final id = await _channel.invokeMethod<int>('getPreviewTextureId');
      return id ?? -1;
    } on PlatformException {
      return -1;
    } on MissingPluginException {
      return -1;
    }
  }

  @override
  Future<MacSystemIntegrationStatus> getSystemIntegrationStatus() async {
    try {
      final map = await _channel.invokeMapMethod<String, Object?>(
        'getSystemIntegrationStatus',
      );
      if (map == null) {
        return const MacSystemIntegrationStatus();
      }
      final rawIps =
          (map['localIpv4Addresses'] as List<Object?>?)
              ?.whereType<String>()
              .toList(growable: false) ??
          const <String>['127.0.0.1'];
      return MacSystemIntegrationStatus(
        cameraExtensionStatus:
            map['cameraExtensionStatus'] as String? ?? 'bundled_ready',
        virtualMicInstalled: map['virtualMicInstalled'] as bool? ?? false,
        runningFromApplications:
            map['runningFromApplications'] as bool? ?? false,
        localIpv4Addresses: rawIps,
      );
    } on PlatformException {
      return const MacSystemIntegrationStatus();
    } on MissingPluginException {
      return const MacSystemIntegrationStatus();
    }
  }

  @override
  Future<String> activateCameraExtension() async {
    try {
      final map = await _channel.invokeMapMethod<String, Object?>(
        'activateCameraExtension',
      );
      return map?['message'] as String? ??
          'Submitted System Extension request.';
    } on PlatformException catch (e) {
      return e.message ?? 'System Extension activation failed.';
    } on MissingPluginException {
      return 'Native macOS channel unavailable in test mode.';
    }
  }

  @override
  Future<void> openSystemExtensionSettings() async {
    try {
      await _channel.invokeMethod<bool>('openSystemExtensionSettings');
    } on Exception {
      // Ignore in headless test environments.
    }
  }

  @override
  Future<(bool installed, String message)>
  installVirtualMicrophoneDriver() async {
    try {
      final map = await _channel.invokeMapMethod<String, Object?>(
        'installVirtualMicrophoneDriver',
      );
      final ok = map?['installed'] as bool? ?? false;
      final msg = map?['message'] as String? ?? 'Virtual microphone updated.';
      return (ok, msg);
    } on Exception catch (e) {
      return (false, 'Virtual microphone install failed: $e');
    }
  }

  @override
  Future<void> updateContinuityEffects(VideoEffectsConfig config) async {
    try {
      await _channel.invokeMethod<bool>(
        'updateContinuityEffects',
        config.toJson(),
      );
    } on Exception {
      // Ignore when running outside native macOS runner.
    }
  }

  @override
  Future<void> setDiagnosticTestPattern({required bool enabled}) async {
    try {
      await _channel.invokeMethod<bool>('setDiagnosticTestPattern', enabled);
    } on Exception {
      // Ignore when running outside native macOS runner.
    }
  }

  @override
  Future<void> startBleProximity(Uint8List payload) async {
    try {
      await _channel.invokeMethod<bool>('startBleProximity', payload);
    } on Exception {
      // Ignore when CoreBluetooth is unavailable.
    }
  }

  @override
  Future<void> updateMenuBarStatus({
    required String summary,
    required bool isStreaming,
  }) async {
    try {
      await _channel.invokeMethod<bool>('updateMenuBarStatus', <String, Object>{
        'summary': summary,
        'isStreaming': isStreaming,
      });
    } on Exception {
      // Ignore in widget tests.
    }
  }

  @override
  Future<void> setCompactWindowMode({required bool compact}) async {
    try {
      await _channel.invokeMethod<bool>('setCompactWindowMode', compact);
    } on Exception {
      // Ignore in widget tests.
    }
  }
}

/// Deterministic in-memory [MacNativeHostClient] for widget and WCAG tests.
class FakeMacNativeHostClient implements MacNativeHostClient {
  /// Creates a [FakeMacNativeHostClient].
  FakeMacNativeHostClient({
    this.previewTextureId = -1,
    MacSystemIntegrationStatus? initialStatus,
  }) : _status =
           initialStatus ??
           const MacSystemIntegrationStatus(
             cameraExtensionStatus: 'active',
             virtualMicInstalled: true,
             runningFromApplications: true,
             localIpv4Addresses: <String>['192.168.1.42'],
           );

  /// Simulated `FlutterTexture` ID (`-1` renders standby slate card cleanly).
  final int previewTextureId;

  MacSystemIntegrationStatus _status;

  /// Last effects configuration applied by the UI.
  VideoEffectsConfig lastEffects = const VideoEffectsConfig();

  /// Whether diagnostic test pattern generation was enabled.
  bool diagnosticEnabled = false;

  /// Whether compact window sizing was requested.
  bool compactMode = false;

  final StreamController<String> _routes = StreamController<String>.broadcast();
  final StreamController<String> _extUpdates =
      StreamController<String>.broadcast();
  final StreamController<String> _bleEndpoints =
      StreamController<String>.broadcast();

  /// Payloads passed to [startBleProximity].
  final List<Uint8List> bleProximityStarts = <Uint8List>[];

  /// Simulates CoreBluetooth reading a phone's proximity record.
  void emitBleProximityEndpoint(String json) => _bleEndpoints.add(json);

  @override
  Stream<String> get menuBarRoutes => _routes.stream;

  @override
  Stream<String> get extensionStatusUpdates => _extUpdates.stream;

  @override
  Stream<String> get bleProximityEndpoints => _bleEndpoints.stream;

  @override
  Future<int> getPreviewTextureId() async => previewTextureId;

  @override
  Future<MacSystemIntegrationStatus> getSystemIntegrationStatus() async =>
      _status;

  @override
  Future<String> activateCameraExtension() async {
    _status = _status.copyWith(cameraExtensionStatus: 'active');
    _extUpdates.add('active');
    return 'LensBridge Camera Extension is active.';
  }

  @override
  Future<void> openSystemExtensionSettings() async {}

  @override
  Future<(bool installed, String message)>
  installVirtualMicrophoneDriver() async {
    _status = _status.copyWith(virtualMicInstalled: true);
    return (true, 'LensBridge Microphone installed.');
  }

  @override
  Future<void> updateContinuityEffects(VideoEffectsConfig config) async {
    lastEffects = config;
  }

  @override
  Future<void> setDiagnosticTestPattern({required bool enabled}) async {
    diagnosticEnabled = enabled;
  }

  @override
  Future<void> startBleProximity(Uint8List payload) async {
    bleProximityStarts.add(payload);
  }

  @override
  Future<void> updateMenuBarStatus({
    required String summary,
    required bool isStreaming,
  }) async {}

  @override
  Future<void> setCompactWindowMode({required bool compact}) async {
    compactMode = compact;
  }
}

/// Keychain-backed cryptographic secret store (`flutter_secure_storage`).
abstract interface class SecureKeyVault {
  /// Reads a secret string from Keychain, or `null` if absent.
  Future<String?> readSecret(String key);

  /// Writes a secret string into Keychain.
  Future<void> writeSecret(String key, String value);
}

/// Production [SecureKeyVault] backed by macOS Keychain via
/// [FlutterSecureStorage].
class FlutterSecureKeyVault implements SecureKeyVault {
  /// Creates a [FlutterSecureKeyVault].
  const FlutterSecureKeyVault([this._storage = const FlutterSecureStorage()]);

  final FlutterSecureStorage _storage;

  @override
  Future<String?> readSecret(String key) async {
    try {
      return await _storage.read(key: key);
    } on Exception {
      return null;
    }
  }

  @override
  Future<void> writeSecret(String key, String value) async {
    try {
      await _storage.write(key: key, value: value);
    } on Exception {
      // Non-fatal if unsigned local runner lacks keychain-access-groups.
    }
  }
}

/// Fast in-memory [SecureKeyVault] for deterministic unit & widget tests.
class InMemoryKeyVault implements SecureKeyVault {
  final Map<String, String> _map = <String, String>{};

  @override
  Future<String?> readSecret(String key) async => _map[key];

  @override
  Future<void> writeSecret(String key, String value) async {
    _map[key] = value;
  }
}
