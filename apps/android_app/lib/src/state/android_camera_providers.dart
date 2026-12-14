import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:logging/logging.dart';

import '../services/android_native_channel.dart';

/// Immutable state of the LensBridge Android Continuity Companion application.
@immutable
class AndroidCompanionState {
  /// Creates an immutable [AndroidCompanionState].
  const AndroidCompanionState({
    this.initialized = false,
    this.deviceStatus = const AndroidDeviceStatus(),
    this.lenses = CameraLensInfo.standardPresets,
    this.telemetry = const TelemetrySnapshot(),
    this.pinnedMac,
    this.oledBlackoutActive = false,
    this.pixelShiftIndex = 0,
    this.pairingBusy = false,
    this.statusMessage,
  });

  /// Whether initialization has completed.
  final bool initialized;

  /// Hardware permissions, battery, thermal, and lid-mount sensor snapshot.
  final AndroidDeviceStatus deviceStatus;

  /// Optical rear camera lenses (`0.5x`, `1x`, `2x`, `3x`).
  final List<CameraLensInfo> lenses;

  /// Live Continuity session and stream telemetry.
  final TelemetrySnapshot telemetry;

  /// Cryptographically pinned macOS Host from Android Keystore, if paired.
  final PairedDevice? pinnedMac;

  /// Whether `#000000` OLED Blackout Dock mode is active.
  final bool oledBlackoutActive;

  /// Burn-in prevention pixel-shift step (`0 .. 7`) rotated every 30 seconds.
  final int pixelShiftIndex;

  /// True while `Noise_XXpsk3` QR pairing or `Noise_IK` reconnect is running.
  final bool pairingBusy;

  /// Transient status feedback banner.
  final String? statusMessage;

  /// Returns a copy with selected fields replaced.
  AndroidCompanionState copyWith({
    bool? initialized,
    AndroidDeviceStatus? deviceStatus,
    List<CameraLensInfo>? lenses,
    TelemetrySnapshot? telemetry,
    PairedDevice? pinnedMac,
    bool? oledBlackoutActive,
    int? pixelShiftIndex,
    bool? pairingBusy,
    String? statusMessage,
  }) => AndroidCompanionState(
    initialized: initialized ?? this.initialized,
    deviceStatus: deviceStatus ?? this.deviceStatus,
    lenses: lenses ?? this.lenses,
    telemetry: telemetry ?? this.telemetry,
    pinnedMac: pinnedMac ?? this.pinnedMac,
    oledBlackoutActive: oledBlackoutActive ?? this.oledBlackoutActive,
    pixelShiftIndex: pixelShiftIndex ?? this.pixelShiftIndex,
    pairingBusy: pairingBusy ?? this.pairingBusy,
    statusMessage: statusMessage ?? this.statusMessage,
  );
}

/// Provides the active [BridgeControllerClient].
final Provider<BridgeControllerClient> androidBridgeClientProvider =
    Provider<BridgeControllerClient>((Ref ref) => RustBridgeControllerClient());

/// Provides the active [AndroidNativeClient].
final Provider<AndroidNativeClient> androidNativeClientProvider =
    Provider<AndroidNativeClient>(
      (Ref ref) => MethodChannelAndroidNativeClient(),
    );

/// Provides the Android Keystore-backed [AndroidSecureVault].
final Provider<AndroidSecureVault> androidSecureVaultProvider =
    Provider<AndroidSecureVault>(
      (Ref ref) => const FlutterAndroidSecureVault(),
    );

/// Enables background hardware-command & burn-in pixel-shift timers (disabled
/// in `testWidgets` so `FakeAsync` completes deterministically).
final Provider<bool> enableAndroidTimersProvider = Provider<bool>(
  (Ref ref) => true,
);

/// Manual Riverpod v3 [NotifierProvider] managing Android Continuity Camera.
final NotifierProvider<AndroidCameraController, AndroidCompanionState>
androidCameraProvider =
    NotifierProvider<AndroidCameraController, AndroidCompanionState>(
      AndroidCameraController.new,
    );

/// Business-logic controller coordinating Android Keystore keys, `Noise_XXpsk3`
/// QR pairing, `Noise_IK` reconnects, hardware command pumping, and `#000000`
/// OLED Blackout Dock mode.
class AndroidCameraController extends Notifier<AndroidCompanionState> {
  static final Logger _log = Logger('AndroidCameraController');
  static const String _keyPriv = 'lensbridge_android_x25519_priv_v1';
  static const String _keyPub = 'lensbridge_android_x25519_pub_v1';
  static const String _keyPinnedMac = 'lensbridge_pinned_mac_json_v1';

  Timer? _commandPumpTimer;
  Timer? _pixelShiftTimer;
  Timer? _autoReconnectTimer;
  bool _reconnectInFlight = false;
  StreamSubscription<bool>? _mountSub;
  StreamSubscription<(int, bool, int)>? _healthSub;
  StreamSubscription<bool>? _quickMountSub;

  @override
  AndroidCompanionState build() {
    ref.onDispose(() {
      _commandPumpTimer?.cancel();
      _pixelShiftTimer?.cancel();
      _autoReconnectTimer?.cancel();
      unawaited(_mountSub?.cancel());
      unawaited(_healthSub?.cancel());
      unawaited(_quickMountSub?.cancel());
    });
    final initialSnap = ref.watch(androidBridgeClientProvider).readTelemetry();
    Future<void>.microtask(_bootstrapAsync);
    return AndroidCompanionState(telemetry: initialSnap);
  }

  Future<void> _bootstrapAsync() async {
    final bridge = ref.read(androidBridgeClientProvider);
    final native = ref.read(androidNativeClientProvider);
    final vault = ref.read(androidSecureVaultProvider);

    final devStatus = await native.getDeviceStatus();
    final savedPriv = await vault.read(_keyPriv);
    final savedPub = await vault.read(_keyPub);

    final identity = await bridge.initNode(
      deviceName: devStatus.deviceModel,
      persistedPrivB64: savedPriv,
      persistedPubB64: savedPub,
      startHostListeners: false,
    );
    await vault.write(_keyPriv, identity.privateKeyB64);
    await vault.write(_keyPub, identity.publicKeyB64);

    bridge.reportThermalAndBattery(
      batteryPercent: devStatus.batteryPercent,
      isCharging: devStatus.isCharging,
      thermalLevel: devStatus.thermalLevel,
    );
    bridge.reportStationaryMount(mounted: devStatus.stationaryMounted);

    final lenses = await native.discoverOpticalLenses();
    final gattPayload = bridge.buildBleProximityPayload(
      candidateIps: devStatus.localIpv4Addresses,
      mounted: devStatus.stationaryMounted,
    );
    await native.startCompanionStandbyService(gattPayload);

    PairedDevice? pinned;
    final rawPinned = await vault.read(_keyPinnedMac);
    if (rawPinned != null && rawPinned.isNotEmpty) {
      try {
        pinned = PairedDevice.fromJsonString(rawPinned);
      } on Exception {
        pinned = null;
      }
    }

    await _subscribeNativeEvents(native, bridge);

    state = state.copyWith(
      initialized: true,
      deviceStatus: devStatus,
      lenses: lenses,
      telemetry: bridge.readTelemetry(),
      pinnedMac: pinned,
    );

    if (ref.read(enableAndroidTimersProvider)) {
      _commandPumpTimer?.cancel();
      _commandPumpTimer = Timer.periodic(
        const Duration(milliseconds: 50),
        (_) => unawaited(pumpPendingHardwareCommands()),
      );
      _pixelShiftTimer?.cancel();
      _pixelShiftTimer = Timer.periodic(
        const Duration(seconds: 30),
        (_) => advanceOledPixelShift(),
      );
      _autoReconnectTimer?.cancel();
      _autoReconnectTimer = Timer.periodic(const Duration(seconds: 5), (_) {
        if (state.pinnedMac != null &&
            state.telemetry.phase == ContinuityPhase.idle &&
            !state.pairingBusy &&
            !_reconnectInFlight) {
          unawaited(reconnectPinnedMac());
        }
      });
    }

    if (pinned != null) {
      unawaited(reconnectPinnedMac());
    }
    _log.info('LensBridge Android Companion ready (${devStatus.deviceModel})');
  }

  Future<void> _subscribeNativeEvents(
    AndroidNativeClient native,
    BridgeControllerClient bridge,
  ) async {
    await _mountSub?.cancel();
    _mountSub = native.stationaryMountChanges.listen((bool mounted) {
      bridge.reportStationaryMount(mounted: mounted);
      state = state.copyWith(
        deviceStatus: state.deviceStatus.copyWith(stationaryMounted: mounted),
        telemetry: bridge.readTelemetry(),
      );
    });

    await _healthSub?.cancel();
    _healthSub = native.deviceHealthChanges.listen(((int, bool, int) h) {
      final (batt, chg, therm) = h;
      bridge.reportThermalAndBattery(
        batteryPercent: batt,
        isCharging: chg,
        thermalLevel: therm,
      );
      state = state.copyWith(
        deviceStatus: state.deviceStatus.copyWith(
          batteryPercent: batt,
          isCharging: chg,
          thermalLevel: therm,
        ),
        telemetry: bridge.readTelemetry(),
      );
    });

    await _quickMountSub?.cancel();
    _quickMountSub = native.quickMountTriggers.listen((_) {
      unawaited(setOledBlackout(enabled: true));
    });
  }

  /// Drains queued camera/encoder commands from Rust and applies them natively.
  Future<void> pumpPendingHardwareCommands() async {
    final bridge = ref.read(androidBridgeClientProvider);
    final native = ref.read(androidNativeClientProvider);
    final commands = bridge.drainHardwareCommands();
    for (final cmd in commands) {
      await native.applyHardwareCommand(cmd);
      if (cmd.commandType == 'set_oled_blackout') {
        state = state.copyWith(oledBlackoutActive: cmd.flagEnabled);
      }
    }
    final snap = bridge.readTelemetry();
    if (snap != state.telemetry) {
      state = state.copyWith(telemetry: snap);
    }
  }

  /// Rotates the OLED Blackout status indicator offset to prevent pixel burn-in.
  void advanceOledPixelShift() {
    if (!state.oledBlackoutActive) {
      return;
    }
    state = state.copyWith(pixelShiftIndex: (state.pixelShiftIndex + 1) % 8);
  }

  /// Executes `Noise_XXpsk3` mutual pairing using a scanned `lensbridge://pair`
  /// QR URI and pins the Mac's X25519 public key in Android Keystore.
  Future<bool> pairFromQrUri(String rawUri) async {
    final trimmed = rawUri.trim();
    if (!trimmed.startsWith('lensbridge://pair')) {
      state = state.copyWith(
        statusMessage: 'Invalid QR code — scan a LensBridge Mac pairing code.',
      );
      return false;
    }

    state = state.copyWith(
      pairingBusy: true,
      statusMessage: 'Performing Noise_XXpsk3 mutual authentication…',
    );
    final bridge = ref.read(androidBridgeClientProvider);
    final vault = ref.read(androidSecureVaultProvider);

    try {
      final hostPubB64 = await bridge.pairFromQr(
        qrUri: trimmed,
        androidDeviceName: state.deviceStatus.deviceModel,
      );
      final qrMeta = _extractQrEndpointMetadata(trimmed);
      final snap = bridge.readTelemetry();
      final pinned = PairedDevice(
        id: hostPubB64.substring(0, hostPubB64.length.clamp(0, 8)),
        name: snap.pairedDeviceName ?? qrMeta.hostName ?? 'MacBook Studio',
        publicKeyB64: hostPubB64,
        fingerprint: hostPubB64.substring(0, hostPubB64.length.clamp(0, 8)),
        lastHostIp: qrMeta.hostIp,
        controlPort: qrMeta.controlPort,
        manufacturer: 'Apple',
        model: 'Mac',
      );
      await vault.write(_keyPinnedMac, pinned.toJsonString());
      state = state.copyWith(
        pairingBusy: false,
        pinnedMac: pinned,
        telemetry: snap,
        statusMessage: 'Paired & encrypted with ${pinned.name}.',
      );
      return true;
    } on Exception catch (e) {
      state = state.copyWith(
        pairingBusy: false,
        statusMessage: 'Pairing failed: $e',
      );
      return false;
    }
  }

  /// Extracts host IP, control port, and host name from a `lensbridge://pair?d=...` URI.
  static ({String hostIp, int controlPort, String? hostName})
  _extractQrEndpointMetadata(String qrUri) {
    try {
      final parsed = Uri.tryParse(qrUri);
      final encoded = parsed?.queryParameters['d'];
      if (encoded != null && encoded.isNotEmpty) {
        final padded = base64Url.normalize(encoded);
        final decoded = utf8.decode(base64Url.decode(padded));
        final json = jsonDecode(decoded) as Map<String, Object?>;
        final ips =
            (json['candidate_ips'] as List<Object?>? ?? const <Object?>[])
                .whereType<String>()
                .where((String ip) => ip.isNotEmpty)
                .toList(growable: false);
        final preferredIp = ips.firstWhere(
          (String ip) => !ip.startsWith('127.') && !ip.startsWith('169.254.'),
          orElse: () => ips.isNotEmpty ? ips.first : '127.0.0.1',
        );
        final port = (json['control_port'] as num?)?.toInt() ?? 55501;
        final hostName = json['host_name'] as String?;
        return (hostIp: preferredIp, controlPort: port, hostName: hostName);
      }
    } on Exception {
      // Fall back to defaults for synthetic test URIs.
    }
    return (hostIp: '127.0.0.1', controlPort: 55501, hostName: null);
  }

  /// Performs 1-RTT `Noise_IK` trusted reconnect to the pinned macOS host.
  Future<void> reconnectPinnedMac({bool userInitiated = false}) async {
    final pinned = state.pinnedMac;
    if (pinned == null || _reconnectInFlight) {
      return;
    }
    _reconnectInFlight = true;
    if (userInitiated) {
      state = state.copyWith(
        pairingBusy: true,
        statusMessage:
            'Reconnecting to ${pinned.name} (${pinned.lastHostIp}:${pinned.controlPort})…',
      );
    }
    final bridge = ref.read(androidBridgeClientProvider);
    try {
      final hostName = await bridge.connectPinnedHost(
        hostIp: pinned.lastHostIp,
        controlPort: pinned.controlPort,
        hostPubB64: pinned.publicKeyB64,
        androidDeviceName: state.deviceStatus.deviceModel,
      );
      state = state.copyWith(
        pairingBusy: false,
        telemetry: bridge.readTelemetry(),
        statusMessage: 'Connected to $hostName (1-RTT Noise_IK).',
      );
    } on Exception catch (e) {
      if (userInitiated) {
        final raw = e.toString();
        final hint = raw.contains('closed during handshake')
            ? ' Mac key may have rotated — scan a fresh QR code.'
            : '';
        state = state.copyWith(
          pairingBusy: false,
          statusMessage:
              'Could not reach ${pinned.name} (${pinned.lastHostIp}): $raw$hint',
        );
      }
    } finally {
      _reconnectInFlight = false;
    }
  }

  /// Switches the active optical rear camera lens (`0.5x`, `1x`, `2x`, `3x`).
  Future<void> selectLens(CameraLensInfo lens) async {
    final bridge = ref.read(androidBridgeClientProvider);
    bridge.selectLens(lens);
    await ref
        .read(androidNativeClientProvider)
        .applyHardwareCommand(
          AndroidHardwareCommand(
            commandType: 'set_lens',
            lensId: lens.lensId,
            zoomRatio: lens.zoomRatio,
          ),
        );
    state = state.copyWith(telemetry: bridge.readTelemetry());
  }

  /// Toggles the rear flash LED torch locally and notifies macOS.
  Future<void> toggleTorch() async {
    final bridge = ref.read(androidBridgeClientProvider);
    final next = !state.telemetry.torchEnabled;
    bridge.setTorchEnabled(enabled: next);
    await ref
        .read(androidNativeClientProvider)
        .applyHardwareCommand(
          AndroidHardwareCommand(
            commandType: 'toggle_torch',
            flagEnabled: next,
          ),
        );
    state = state.copyWith(telemetry: bridge.readTelemetry());
  }

  /// Engages or unlocks `#000000` OLED Blackout Dock mode, detaching local
  /// preview from `Camera2` to eliminate OLED & GPU power draw.
  Future<void> setOledBlackout({required bool enabled}) async {
    final bridge = ref.read(androidBridgeClientProvider);
    bridge.setOledBlackout(enabled: enabled);
    await ref
        .read(androidNativeClientProvider)
        .setOledBlackoutWindow(enabled: enabled);
    state = state.copyWith(
      oledBlackoutActive: enabled,
      telemetry: bridge.readTelemetry(),
    );
  }

  /// Requests Camera, Microphone, Bluetooth, and Notification permissions.
  Future<void> requestPermissions() async {
    final native = ref.read(androidNativeClientProvider);
    await native.requestMediaPermissions();
    final updated = await native.getDeviceStatus();
    state = state.copyWith(deviceStatus: updated);
  }

  /// Opens Android 14+ Full-Screen Wake settings.
  Future<void> openFullScreenWakeSettings() =>
      ref.read(androidNativeClientProvider).openFullScreenIntentSettings();

  /// Opens One UI / HyperOS unrestricted background battery settings.
  Future<void> openBatterySettings() =>
      ref.read(androidNativeClientProvider).openBatteryOptimizationSettings();
}
