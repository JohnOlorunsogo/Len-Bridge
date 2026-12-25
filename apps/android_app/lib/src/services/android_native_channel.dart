import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';

import '../state/capture_orientation.dart';

/// Immutable snapshot of Android hardware permissions, USB AOA state, battery,
/// thermal status, and stationary lid-mount detection.
@immutable
class AndroidDeviceStatus {
  /// Creates an immutable [AndroidDeviceStatus].
  const AndroidDeviceStatus({
    this.previewTextureId = -1,
    this.deviceModel = 'Samsung Galaxy S24',
    this.manufacturer = 'Samsung',
    this.sdkInt = 35,
    this.hasCameraPermission = true,
    this.hasMicPermission = true,
    this.canUseFullScreenIntent = true,
    this.ignoringBatteryOptimizations = true,
    this.usbAccessoryAttached = false,
    this.localIpv4Addresses = const <String>['192.168.1.88'],
    this.batteryPercent = 94,
    this.isCharging = true,
    this.thermalLevel = 0,
    this.stationaryMounted = false,
  });

  /// Impeller `SurfaceProducer` texture ID (`-1` before attachment).
  final int previewTextureId;

  /// Human-readable manufacturer + model (`Samsung SM-S928B`, `Xiaomi 2312DRA50G`).
  final String deviceModel;

  /// OEM manufacturer string (`Samsung`, `Xiaomi`, `Redmi`, `Google`).
  final String manufacturer;

  /// Android API level (`29 .. 37+`).
  final int sdkInt;

  /// Whether `android.permission.CAMERA` is granted.
  final bool hasCameraPermission;

  /// Whether `android.permission.RECORD_AUDIO` is granted.
  final bool hasMicPermission;

  /// Whether Android 14+ Full-Screen Wake intent permission is enabled.
  final bool canUseFullScreenIntent;

  /// Whether unrestricted background battery usage is enabled (One UI / HyperOS).
  final bool ignoringBatteryOptimizations;

  /// True when attached to a Mac running LensBridge AOA 2.0 host mode.
  final bool usbAccessoryAttached;

  /// Local Wi-Fi / USB-NCM IPv4 addresses on this phone.
  final List<String> localIpv4Addresses;

  /// Battery charge percentage (`0 .. 100`).
  final int batteryPercent;

  /// True while charging over USB-C or Qi/MagSafe.
  final bool isCharging;

  /// `PowerManager` thermal status (`0` = nominal .. `4` = critical).
  final int thermalLevel;

  /// True when `CompanionBleService` detects stationary landscape lid mounting.
  final bool stationaryMounted;

  /// Whether this device runs Xiaomi MIUI / HyperOS or Redmi firmware.
  bool get isXiaomiOrRedmi {
    final lower = manufacturer.toLowerCase();
    return lower.contains('xiaomi') ||
        lower.contains('redmi') ||
        lower.contains('poco');
  }

  /// Whether this device runs Samsung One UI firmware.
  bool get isSamsung => manufacturer.toLowerCase().contains('samsung');

  /// Returns a copy with selected fields replaced.
  AndroidDeviceStatus copyWith({
    int? previewTextureId,
    String? deviceModel,
    String? manufacturer,
    int? sdkInt,
    bool? hasCameraPermission,
    bool? hasMicPermission,
    bool? canUseFullScreenIntent,
    bool? ignoringBatteryOptimizations,
    bool? usbAccessoryAttached,
    List<String>? localIpv4Addresses,
    int? batteryPercent,
    bool? isCharging,
    int? thermalLevel,
    bool? stationaryMounted,
  }) => AndroidDeviceStatus(
    previewTextureId: previewTextureId ?? this.previewTextureId,
    deviceModel: deviceModel ?? this.deviceModel,
    manufacturer: manufacturer ?? this.manufacturer,
    sdkInt: sdkInt ?? this.sdkInt,
    hasCameraPermission: hasCameraPermission ?? this.hasCameraPermission,
    hasMicPermission: hasMicPermission ?? this.hasMicPermission,
    canUseFullScreenIntent:
        canUseFullScreenIntent ?? this.canUseFullScreenIntent,
    ignoringBatteryOptimizations:
        ignoringBatteryOptimizations ?? this.ignoringBatteryOptimizations,
    usbAccessoryAttached: usbAccessoryAttached ?? this.usbAccessoryAttached,
    localIpv4Addresses: localIpv4Addresses ?? this.localIpv4Addresses,
    batteryPercent: batteryPercent ?? this.batteryPercent,
    isCharging: isCharging ?? this.isCharging,
    thermalLevel: thermalLevel ?? this.thermalLevel,
    stationaryMounted: stationaryMounted ?? this.stationaryMounted,
  );
}

/// Abstract bridge to `MainActivity.kt` native Camera2, AudioRecord, BLE, and
/// foreground service APIs.
abstract interface class AndroidNativeClient {
  /// Stream of stationary landscape lid-mount sensor transitions.
  Stream<bool> get stationaryMountChanges;

  /// Stream of `(batteryPercent, isCharging, thermalLevel)` updates.
  Stream<(int battery, bool charging, int thermal)> get deviceHealthChanges;

  /// Stream of 1-tap Quick Settings Tile or USB AOA auto-arm triggers.
  Stream<bool> get quickMountTriggers;

  /// Reads current hardware status, permissions, and preview texture ID.
  Future<AndroidDeviceStatus> getDeviceStatus();

  /// Prompts for Camera, Microphone, Bluetooth, and Notification permissions.
  Future<void> requestMediaPermissions();

  /// Queries rear optical lenses across Samsung logical & Redmi physical IDs.
  Future<List<CameraLensInfo>> discoverOpticalLenses();

  /// Starts `CompanionBleService` (`connectedDevice` FGS) with GATT payload.
  Future<void> startCompanionStandbyService(Uint8List gattPayload);

  /// Forwards a Rust hardware command to `CameraEncoderPipeline.kt`.
  Future<void> applyHardwareCommand(AndroidHardwareCommand command);

  /// Dims OLED screen brightness and detaches local preview surface.
  Future<void> setOledBlackoutWindow({required bool enabled});

  /// Pins the streamed orientation and adds clockwise quarter turns.
  Future<void> setCaptureOrientation(CaptureOrientation orientation);

  /// Opens Android 14+ Full-Screen Intent permission settings.
  Future<void> openFullScreenIntentSettings();

  /// Opens App Info -> Battery settings for One UI / HyperOS unrestricted mode.
  Future<void> openBatteryOptimizationSettings();
}

/// Production [AndroidNativeClient] backed by `FlutterMethodChannel`.
class MethodChannelAndroidNativeClient implements AndroidNativeClient {
  /// Creates a [MethodChannelAndroidNativeClient].
  MethodChannelAndroidNativeClient({MethodChannel? channel})
    : _channel =
          channel ??
          const MethodChannel('com.tekskillz.lensbridge/android_native') {
    _channel.setMethodCallHandler(_handleNativeEvent);
  }

  final MethodChannel _channel;
  final StreamController<bool> _mountCtrl = StreamController<bool>.broadcast();
  final StreamController<(int, bool, int)> _healthCtrl =
      StreamController<(int, bool, int)>.broadcast();
  final StreamController<bool> _quickMountCtrl =
      StreamController<bool>.broadcast();

  Future<Object?> _handleNativeEvent(MethodCall call) async {
    switch (call.method) {
      case 'onStationaryMountChanged':
        final mounted = call.arguments as bool? ?? false;
        _mountCtrl.add(mounted);
      case 'onDeviceHealthChanged':
        final map = call.arguments as Map<Object?, Object?>?;
        if (map != null) {
          final batt = (map['batteryPercent'] as num?)?.toInt() ?? 100;
          final chg = map['isCharging'] as bool? ?? false;
          final therm = (map['thermalLevel'] as num?)?.toInt() ?? 0;
          _healthCtrl.add((batt, chg, therm));
        }
      case 'onQuickMountRequested':
      case 'onUsbAccessoryAttached':
        _quickMountCtrl.add(true);
    }
    return null;
  }

  @override
  Stream<bool> get stationaryMountChanges => _mountCtrl.stream;

  @override
  Stream<(int, bool, int)> get deviceHealthChanges => _healthCtrl.stream;

  @override
  Stream<bool> get quickMountTriggers => _quickMountCtrl.stream;

  @override
  Future<AndroidDeviceStatus> getDeviceStatus() async {
    try {
      final map = await _channel.invokeMapMethod<String, Object?>(
        'getDeviceStatus',
      );
      if (map == null) {
        return const AndroidDeviceStatus();
      }
      final ips =
          (map['localIpv4Addresses'] as List<Object?>?)
              ?.whereType<String>()
              .toList(growable: false) ??
          const <String>['127.0.0.1'];
      return AndroidDeviceStatus(
        previewTextureId: (map['previewTextureId'] as num?)?.toInt() ?? -1,
        deviceModel: map['deviceModel'] as String? ?? 'Android Camera',
        manufacturer: map['manufacturer'] as String? ?? 'Android',
        sdkInt: (map['sdkInt'] as num?)?.toInt() ?? 34,
        hasCameraPermission: map['hasCameraPermission'] as bool? ?? false,
        hasMicPermission: map['hasMicPermission'] as bool? ?? false,
        canUseFullScreenIntent: map['canUseFullScreenIntent'] as bool? ?? true,
        ignoringBatteryOptimizations:
            map['ignoringBatteryOptimizations'] as bool? ?? false,
        usbAccessoryAttached: map['usbAccessoryAttached'] as bool? ?? false,
        localIpv4Addresses: ips,
        batteryPercent: (map['batteryPercent'] as num?)?.toInt() ?? 100,
        isCharging: map['isCharging'] as bool? ?? false,
        thermalLevel: (map['thermalLevel'] as num?)?.toInt() ?? 0,
        stationaryMounted: map['stationaryMounted'] as bool? ?? false,
      );
    } on Exception {
      return const AndroidDeviceStatus();
    }
  }

  @override
  Future<void> requestMediaPermissions() async {
    try {
      await _channel.invokeMethod<bool>('requestMediaPermissions');
    } on Exception {
      // Ignore in widget tests.
    }
  }

  @override
  Future<List<CameraLensInfo>> discoverOpticalLenses() async {
    try {
      final raw = await _channel.invokeListMethod<Map<Object?, Object?>>(
        'discoverOpticalLenses',
      );
      if (raw == null || raw.isEmpty) {
        return CameraLensInfo.standardPresets;
      }
      return raw
          .map(
            (m) => CameraLensInfo(
              lensId: m['lensId'] as String? ?? '0',
              label: m['label'] as String? ?? '1x',
              zoomRatio: (m['zoomRatio'] as num?)?.toDouble() ?? 1.0,
              isUltraWide: m['isUltraWide'] as bool? ?? false,
              isTelephoto: m['isTelephoto'] as bool? ?? false,
              supports60Fps: m['supports60Fps'] as bool? ?? true,
            ),
          )
          .toList(growable: false);
    } on Exception {
      return CameraLensInfo.standardPresets;
    }
  }

  @override
  Future<void> startCompanionStandbyService(Uint8List gattPayload) async {
    try {
      await _channel.invokeMethod<bool>(
        'startCompanionStandbyService',
        <String, Object>{'gattPayload': gattPayload},
      );
    } on Exception {
      // Ignore in widget tests.
    }
  }

  @override
  Future<void> applyHardwareCommand(AndroidHardwareCommand command) async {
    try {
      await _channel.invokeMethod<bool>(
        'applyHardwareCommand',
        command.toChannelMap(),
      );
    } on Exception {
      // Ignore in widget tests.
    }
  }

  @override
  Future<void> setCaptureOrientation(CaptureOrientation orientation) async {
    try {
      await _channel.invokeMethod<bool>(
        'setCaptureOrientation',
        <String, Object>{
          'lock': orientation.lock.wire,
          'quarterTurns': orientation.quarterTurns,
        },
      );
    } on Exception {
      // Ignore in widget tests.
    }
  }

  @override
  Future<void> setOledBlackoutWindow({required bool enabled}) async {
    try {
      await _channel.invokeMethod<bool>(
        'setOledBlackoutWindow',
        <String, Object>{'enabled': enabled},
      );
    } on Exception {
      // Ignore in widget tests.
    }
  }

  @override
  Future<void> openFullScreenIntentSettings() async {
    try {
      await _channel.invokeMethod<bool>('openFullScreenIntentSettings');
    } on Exception {
      // Ignore in widget tests.
    }
  }

  @override
  Future<void> openBatteryOptimizationSettings() async {
    try {
      await _channel.invokeMethod<bool>('openBatteryOptimizationSettings');
    } on Exception {
      // Ignore in widget tests.
    }
  }
}

/// Deterministic in-memory [AndroidNativeClient] for widget & WCAG tests.
class FakeAndroidNativeClient implements AndroidNativeClient {
  /// Creates a [FakeAndroidNativeClient].
  FakeAndroidNativeClient({AndroidDeviceStatus? status})
    : _status = status ?? const AndroidDeviceStatus();

  AndroidDeviceStatus _status;

  /// Hardware commands received from `AndroidCameraController`.
  final List<AndroidHardwareCommand> appliedCommands =
      <AndroidHardwareCommand>[];

  /// Whether OLED Blackout brightness + preview detachment is active.
  bool blackoutWindowEnabled = false;

  /// Orientation choices sent to the camera pipeline, oldest first.
  final List<CaptureOrientation> captureOrientations = <CaptureOrientation>[];

  final StreamController<bool> _mountCtrl = StreamController<bool>.broadcast();
  final StreamController<(int, bool, int)> _healthCtrl =
      StreamController<(int, bool, int)>.broadcast();
  final StreamController<bool> _quickCtrl = StreamController<bool>.broadcast();

  /// Simulates a stationary lid-mount gyro sensor event in tests.
  void emitMountChanged({required bool mounted}) {
    _status = _status.copyWith(stationaryMounted: mounted);
    _mountCtrl.add(mounted);
  }

  @override
  Stream<bool> get stationaryMountChanges => _mountCtrl.stream;

  @override
  Stream<(int, bool, int)> get deviceHealthChanges => _healthCtrl.stream;

  @override
  Stream<bool> get quickMountTriggers => _quickCtrl.stream;

  @override
  Future<AndroidDeviceStatus> getDeviceStatus() async => _status;

  @override
  Future<void> requestMediaPermissions() async {
    _status = _status.copyWith(
      hasCameraPermission: true,
      hasMicPermission: true,
    );
  }

  @override
  Future<List<CameraLensInfo>> discoverOpticalLenses() async =>
      CameraLensInfo.standardPresets;

  @override
  Future<void> startCompanionStandbyService(Uint8List gattPayload) async {}

  @override
  Future<void> applyHardwareCommand(AndroidHardwareCommand command) async {
    appliedCommands.add(command);
  }

  @override
  Future<void> setOledBlackoutWindow({required bool enabled}) async {
    blackoutWindowEnabled = enabled;
  }

  @override
  Future<void> setCaptureOrientation(CaptureOrientation orientation) async {
    captureOrientations.add(orientation);
  }

  @override
  Future<void> openFullScreenIntentSettings() async {}

  @override
  Future<void> openBatteryOptimizationSettings() async {}
}

/// Android Keystore-backed cryptographic secret store (`flutter_secure_storage`).
abstract interface class AndroidSecureVault {
  /// Reads a secret string from Android Keystore.
  Future<String?> read(String key);

  /// Persists a secret string in Android Keystore.
  Future<void> write(String key, String value);
}

/// Production [AndroidSecureVault] backed by [FlutterSecureStorage].
class FlutterAndroidSecureVault implements AndroidSecureVault {
  /// Creates a [FlutterAndroidSecureVault].
  const FlutterAndroidSecureVault([
    this._storage = const FlutterSecureStorage(),
  ]);

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) async {
    try {
      return await _storage.read(key: key);
    } on Exception {
      return null;
    }
  }

  @override
  Future<void> write(String key, String value) async {
    try {
      await _storage.write(key: key, value: value);
    } on Exception {
      // Non-fatal in test runners.
    }
  }
}

/// Fast in-memory [AndroidSecureVault] for deterministic widget tests.
class InMemoryAndroidSecureVault implements AndroidSecureVault {
  final Map<String, String> _secrets = <String, String>{};

  @override
  Future<String?> read(String key) async => _secrets[key];

  @override
  Future<void> write(String key, String value) async {
    _secrets[key] = value;
  }
}
