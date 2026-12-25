import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:logging/logging.dart';

import '../services/android_native_channel.dart';
import 'capture_orientation.dart';

export 'capture_orientation.dart';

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
    this.statusIsProblem = false,
    this.captureOrientation = const CaptureOrientation(),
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

  /// Whether [statusMessage] reports something that went wrong (and so is
  /// worth showing on the home screen, not only where it happened).
  final bool statusIsProblem;

  /// Orientation lock and extra rotation applied to the streamed picture.
  final CaptureOrientation captureOrientation;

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
    bool? statusIsProblem,
    CaptureOrientation? captureOrientation,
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
    statusIsProblem: statusIsProblem ?? this.statusIsProblem,
    captureOrientation: captureOrientation ?? this.captureOrientation,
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
  static const String _keyOrientation = 'lensbridge_capture_orientation_v1';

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
    // The Mac's lens buttons must open these exact camera IDs (e.g. a Redmi's
    // standalone ultra-wide is a separate physical camera, not zoom 0.5 on "0").
    bridge.reportCapabilities(
      manufacturer: devStatus.manufacturer,
      model: devStatus.deviceModel,
      sdkInt: devStatus.sdkInt,
      lenses: lenses,
    );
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

    // A mount's orientation rarely changes, so the choice survives restarts.
    final orientation = CaptureOrientation.decode(
      await vault.read(_keyOrientation),
    );
    await native.setCaptureOrientation(orientation);

    state = state.copyWith(
      initialized: true,
      deviceStatus: devStatus,
      lenses: lenses,
      telemetry: bridge.readTelemetry(),
      pinnedMac: pinned,
      captureOrientation: orientation,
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
        statusMessage:
            'Invalid QR code. Scan the code shown in LensBridge on your Mac.',
        statusIsProblem: true,
      );
      return false;
    }

    state = state.copyWith(
      pairingBusy: true,
      statusMessage: 'Pairing…',
      statusIsProblem: false,
    );
    final bridge = ref.read(androidBridgeClientProvider);
    final vault = ref.read(androidSecureVaultProvider);

    try {
      final paired = await bridge.pairFromQr(
        qrUri: trimmed,
        androidDeviceName: state.deviceStatus.deviceModel,
      );
      final snap = bridge.readTelemetry();
      // Pin what Rust actually used: the candidate IP that answered and the
      // SHA-256 fingerprint shown on the Mac, not guesses from the QR text.
      final pinned = PairedDevice(
        id: paired.hostFingerprint,
        name: paired.hostName.isNotEmpty
            ? paired.hostName
            : (snap.pairedDeviceName ?? 'MacBook Studio'),
        publicKeyB64: paired.hostPublicKeyB64,
        fingerprint: paired.hostFingerprint,
        lastHostIp: paired.hostIp,
        controlPort: paired.controlPort,
        manufacturer: 'Apple',
        model: 'Mac',
      );
      await vault.write(_keyPinnedMac, pinned.toJsonString());
      state = state.copyWith(
        pairingBusy: false,
        pinnedMac: pinned,
        telemetry: snap,
        statusMessage: 'Paired with ${pinned.name}.',
        statusIsProblem: false,
      );
      return true;
    } on Exception catch (e) {
      _log.warning('QR pairing failed: $e');
      state = state.copyWith(
        pairingBusy: false,
        statusMessage:
            'Pairing failed. Make sure the Mac and phone are on the same '
            'Wi-Fi, then scan a fresh code.',
        statusIsProblem: true,
      );
      return false;
    }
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
        statusMessage: 'Reconnecting to ${pinned.name}…',
        statusIsProblem: false,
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
        statusMessage: 'Connected to $hostName.',
        statusIsProblem: false,
      );
    } on Exception catch (e) {
      if (userInitiated) {
        final raw = e.toString();
        _log.warning('Reconnect to ${pinned.lastHostIp} failed: $raw');
        final message = raw.contains('closed during handshake')
            ? '${pinned.name} no longer recognises this phone. Pair again '
                  'by scanning the code on your Mac.'
            : "Couldn't reach ${pinned.name}. Check that it's awake and on "
                  'the same Wi-Fi, or connect a USB cable.';
        state = state.copyWith(
          pairingBusy: false,
          statusMessage: message,
          statusIsProblem: true,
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

  /// Streams in [lock] orientation, keeping the current extra rotation.
  Future<void> setOrientationLock(CaptureOrientationLock lock) =>
      _applyCaptureOrientation(state.captureOrientation.withLock(lock));

  /// Rotates the streamed picture a further 90° clockwise.
  Future<void> rotateCaptureClockwise() =>
      _applyCaptureOrientation(state.captureOrientation.rotatedClockwise());

  Future<void> _applyCaptureOrientation(CaptureOrientation next) async {
    state = state.copyWith(captureOrientation: next);
    await ref.read(androidNativeClientProvider).setCaptureOrientation(next);
    await ref
        .read(androidSecureVaultProvider)
        .write(_keyOrientation, next.encode());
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
