import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:logging/logging.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/macos_native_channel.dart';
import '../services/resilient_key_vault.dart';

/// Immutable UI & session state of the LensBridge macOS Studio & Menu Bar app.
@immutable
class MacStudioState {
  /// Creates an immutable [MacStudioState].
  const MacStudioState({
    this.initialized = false,
    this.previewTextureId = -1,
    this.hostFingerprint = 'initializing',
    this.telemetry = const TelemetrySnapshot(),
    this.effects = const VideoEffectsConfig(),
    this.integrationStatus = const MacSystemIntegrationStatus(),
    this.qrTicket,
    this.usbDevices = const <DiscoveredPeer>[],
    this.diagnosticFeedEnabled = false,
    this.compactWindowMode = false,
    this.statusBanner,
    this.lenses = CameraLensInfo.standardPresets,
  });

  /// Whether node initialization has completed.
  final bool initialized;

  /// Registered zero-copy `FlutterTexture` ID (`-1` before first frame).
  final int previewTextureId;

  /// 8-hex-character SHA-256 fingerprint of this Mac's X25519 static key.
  final String hostFingerprint;

  /// Live Continuity session and hardware telemetry snapshot.
  final TelemetrySnapshot telemetry;

  /// Mac-side Apple Neural Engine & Metal Continuity effects configuration.
  final VideoEffectsConfig effects;

  /// System Extension (`CMIOExtension`) and CoreAudio HAL status.
  final MacSystemIntegrationStatus integrationStatus;

  /// Active 5-minute `Noise_XXpsk3` QR pairing ticket.
  final QrPairingTicket? qrTicket;

  /// Attached Samsung, Redmi, Pixel, or other Android USB/ADB devices.
  final List<DiscoveredPeer> usbDevices;

  /// Whether the synthetic 30fps `IOSurface` diagnostic pattern is running.
  final bool diagnosticFeedEnabled;

  /// Whether the app is currently sized as a compact Menu Bar control panel.
  final bool compactWindowMode;

  /// Lens buttons: the phone's reported lenses, or generic presets until then.
  final List<CameraLensInfo> lenses;

  /// Optional transient status message displayed in onboarding/pairing banners.
  final String? statusBanner;

  /// Returns a copy with selected fields replaced.
  MacStudioState copyWith({
    bool? initialized,
    int? previewTextureId,
    String? hostFingerprint,
    TelemetrySnapshot? telemetry,
    VideoEffectsConfig? effects,
    MacSystemIntegrationStatus? integrationStatus,
    QrPairingTicket? qrTicket,
    List<DiscoveredPeer>? usbDevices,
    bool? diagnosticFeedEnabled,
    bool? compactWindowMode,
    List<CameraLensInfo>? lenses,
    String? statusBanner,
  }) => MacStudioState(
    initialized: initialized ?? this.initialized,
    previewTextureId: previewTextureId ?? this.previewTextureId,
    hostFingerprint: hostFingerprint ?? this.hostFingerprint,
    telemetry: telemetry ?? this.telemetry,
    effects: effects ?? this.effects,
    integrationStatus: integrationStatus ?? this.integrationStatus,
    qrTicket: qrTicket ?? this.qrTicket,
    usbDevices: usbDevices ?? this.usbDevices,
    diagnosticFeedEnabled: diagnosticFeedEnabled ?? this.diagnosticFeedEnabled,
    compactWindowMode: compactWindowMode ?? this.compactWindowMode,
    lenses: lenses ?? this.lenses,
    statusBanner: statusBanner ?? this.statusBanner,
  );
}

/// Provides the active [BridgeControllerClient] (overridable in widget tests).
final Provider<BridgeControllerClient> bridgeClientProvider =
    Provider<BridgeControllerClient>((Ref ref) => RustBridgeControllerClient());

/// Provides the active [MacNativeHostClient] (overridable in widget tests).
final Provider<MacNativeHostClient> macNativeClientProvider =
    Provider<MacNativeHostClient>(
      (Ref ref) => MethodChannelMacNativeHostClient(),
    );

/// Provides the Keychain-backed [SecureKeyVault] (overridable in widget tests).
final Provider<SecureKeyVault> secureKeyVaultProvider =
    Provider<SecureKeyVault>((Ref ref) => ResilientKeyVault());

/// Whether periodic background telemetry polling is enabled (disabled in
/// deterministic `testWidgets` to avoid pending timer assertions).
final Provider<bool> enableTelemetryTimerProvider = Provider<bool>(
  (Ref ref) => true,
);

/// Manual Riverpod v3 [NotifierProvider] managing macOS Studio state.
final NotifierProvider<MacStudioController, MacStudioState> macStudioProvider =
    NotifierProvider<MacStudioController, MacStudioState>(
      MacStudioController.new,
    );

/// Business-logic controller coordinating Rust control FFI, Swift media
/// effects, Keychain X25519 keys, and System Extension lifecycle.
class MacStudioController extends Notifier<MacStudioState> {
  static final Logger _log = Logger('MacStudioController');
  static const String _keyPriv = 'lensbridge_mac_x25519_priv_v1';
  static const String _keyPub = 'lensbridge_mac_x25519_pub_v1';
  static const String _keyTrustedPhones = 'lensbridge_mac_trusted_phones_v1';
  static const String _prefEffects = 'lensbridge_mac_effects_v1';

  Timer? _pollTimer;
  StreamSubscription<String>? _extSub;
  StreamSubscription<String>? _bleSub;

  /// Whether a LensBridge window is on screen (from the app lifecycle).
  bool _windowVisible = true;

  /// Mounted widgets that show the live preview (see [PreviewDemandScope]).
  int _previewViews = 0;

  /// Last value sent to Rust, to avoid redundant demand updates.
  bool? _previewDemandSent;

  AppLifecycleListener? _lifecycle;

  /// Trusted phone keys last written to the vault (JSON list), to save only on change.
  String? _savedTrustedPhonesJson;

  @override
  MacStudioState build() {
    ref.onDispose(() {
      _pollTimer?.cancel();
      unawaited(_extSub?.cancel());
      unawaited(_bleSub?.cancel());
      _lifecycle?.dispose();
    });
    _lifecycle = AppLifecycleListener(onStateChange: _onLifecycleChanged);
    final bridge = ref.watch(bridgeClientProvider);
    final initialTelemetry = bridge.readTelemetry();
    Future<void>.microtask(_bootstrapAsync);
    return MacStudioState(telemetry: initialTelemetry);
  }

  Future<void> _bootstrapAsync() async {
    final bridge = ref.read(bridgeClientProvider);
    final native = ref.read(macNativeClientProvider);
    final vault = ref.read(secureKeyVaultProvider);

    _syncPreviewDemand();

    final savedPriv = await vault.readSecret(_keyPriv);
    final savedPub = await vault.readSecret(_keyPub);
    final hostName = _resolveLocalHostName();

    final identity = await bridge.initNode(
      deviceName: hostName,
      persistedPrivB64: savedPriv,
      persistedPubB64: savedPub,
      startHostListeners: true,
    );
    await vault.writeSecret(_keyPriv, identity.privateKeyB64);
    await vault.writeSecret(_keyPub, identity.publicKeyB64);
    await _restoreTrustedPhones(
      vault: vault,
      freshIdentity: savedPriv == null || savedPub == null,
    );

    final savedEffects = await _loadPersistedEffects();
    await native.updateContinuityEffects(savedEffects);

    final texId = await native.getPreviewTextureId();
    final integration = await native.getSystemIntegrationStatus();
    final qr = bridge.createQrTicket(integration.localIpv4Addresses);
    final usb = await bridge.scanUsbAndAdbDevices();
    final snap = bridge.readTelemetry();

    await _startBleProximity(bridge, native, integration.localIpv4Addresses);

    await _extSub?.cancel();
    _extSub = native.extensionStatusUpdates.listen((String nextStatus) {
      state = state.copyWith(
        integrationStatus: state.integrationStatus.copyWith(
          cameraExtensionStatus: nextStatus,
        ),
      );
    });

    state = state.copyWith(
      initialized: true,
      previewTextureId: texId,
      hostFingerprint: identity.publicFingerprint,
      telemetry: snap,
      effects: savedEffects,
      integrationStatus: integration,
      qrTicket: qr,
      usbDevices: usb,
    );

    await _syncMenuBarSummary(snap);

    if (ref.read(enableTelemetryTimerProvider)) {
      _pollTimer?.cancel();
      _pollTimer = Timer.periodic(
        const Duration(milliseconds: 500),
        (_) => refreshTelemetry(),
      );
    }
    _log.info('LensBridge macOS Studio initialized (${identity.controlPort})');
  }

  /// Advertises this Mac's addresses over Bluetooth and listens for nearby
  /// phones' proximity records, which tell Rust when a trusted phone is docked.
  /// Works when the Wi-Fi network filters mDNS. Bluetooth being off or denied
  /// only loses this hint.
  Future<void> _startBleProximity(
    BridgeControllerClient bridge,
    MacNativeHostClient native,
    List<String> lanIps,
  ) async {
    await _bleSub?.cancel();
    _bleSub = native.bleProximityEndpoints.listen((String json) {
      try {
        bridge.ingestBleProximityPayload(
          Uint8List.fromList(utf8.encode(json)),
        );
      } on Object catch (e) {
        _log.fine('Ignoring malformed BLE proximity record: $e');
      }
    });
    try {
      await native.startBleProximity(
        bridge.buildBleProximityPayload(candidateIps: lanIps, mounted: false),
      );
    } on Object catch (e) {
      _log.warning('BLE proximity unavailable: $e');
    }
  }

  /// Hands Rust the phones allowed to reconnect with Noise_IK. A fresh identity
  /// starts with none (only QR pairing adds phones). A Mac upgraded from a build
  /// without pinning has no saved list: Rust then pins the first phone that
  /// reconnects, so existing pairings keep working.
  Future<void> _restoreTrustedPhones({
    required SecureKeyVault vault,
    required bool freshIdentity,
  }) async {
    final bridge = ref.read(bridgeClientProvider);
    final raw = await vault.readSecret(_keyTrustedPhones);
    if (raw != null) {
      try {
        final keys = (jsonDecode(raw) as List<Object?>).whereType<String>();
        bridge.setTrustedPeerKeys(keys.toList());
        _savedTrustedPhonesJson = raw;
        return;
      } on Object catch (e) {
        _log.warning('Corrupt trusted phone list; requiring re-pairing: $e');
      }
    }
    if (raw != null || freshIdentity) {
      bridge.setTrustedPeerKeys(const <String>[]);
    }
    await _persistTrustedPhones();
  }

  /// Saves Rust's trusted phone list when pairing (or migration) changed it.
  Future<void> _persistTrustedPhones() async {
    final keys = ref.read(bridgeClientProvider).getTrustedPeerKeys();
    if (keys == null) return;
    final encoded = jsonEncode(keys);
    if (encoded == _savedTrustedPhonesJson) return;
    _savedTrustedPhonesJson = encoded;
    await ref.read(secureKeyVaultProvider).writeSecret(_keyTrustedPhones, encoded);
  }

  String _resolveLocalHostName() {
    try {
      final raw = Platform.localHostname;
      return raw.isEmpty ? 'MacBook Studio' : raw;
    } on Exception {
      return 'MacBook Studio';
    }
  }

  Future<VideoEffectsConfig> _loadPersistedEffects() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefEffects);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw) as Map<String, Object?>;
        return VideoEffectsConfig.fromJson(decoded);
      }
    } on Exception {
      // Ignore missing SharedPreferences plugin in isolated tests.
    }
    return const VideoEffectsConfig();
  }

  Future<void> _persistEffects(VideoEffectsConfig next) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefEffects, jsonEncode(next.toJson()));
    } on Exception {
      // Non-fatal in widget tests without SharedPreferences mock.
    }
  }

  Future<void> _syncMenuBarSummary(TelemetrySnapshot snap) async {
    final peer = snap.pairedDeviceName ?? 'No Phone Connected';
    final summary = snap.phase.isStreaming
        ? 'LensBridge · $peer (${snap.transport.label})'
        : 'LensBridge · Standby ($peer)';
    await ref
        .read(macNativeClientProvider)
        .updateMenuBarStatus(
          summary: summary,
          isStreaming: snap.phase.isStreaming,
        );
  }

  /// A widget showing the live preview appeared.
  void attachPreviewView() {
    _previewViews++;
    _syncPreviewDemand();
  }

  /// A widget showing the live preview went away.
  void detachPreviewView() {
    if (_previewViews > 0) _previewViews--;
    _syncPreviewDemand();
  }

  void _onLifecycleChanged(AppLifecycleState next) {
    // `inactive` = visible but not frontmost; `hidden` = Cmd-H, minimized or
    // closed to the Menu Bar.
    _windowVisible =
        next == AppLifecycleState.resumed || next == AppLifecycleState.inactive;
    _syncPreviewDemand();
  }

  /// The phone camera only needs to run for the Mac preview while someone can
  /// see it; otherwise it drops to 0 W armed standby (virtual-camera consumers
  /// such as Zoom keep it running on their own).
  void _syncPreviewDemand() {
    final open = _windowVisible && _previewViews > 0;
    if (open == _previewDemandSent) return;
    _previewDemandSent = open;
    ref.read(bridgeClientProvider).setCompanionPreviewOpen(isOpen: open);
  }

  /// Polls the latest Continuity session & telemetry snapshot from Rust.
  void refreshTelemetry() {
    final snap = ref.read(bridgeClientProvider).readTelemetry();
    if (snap != state.telemetry) {
      state = state.copyWith(telemetry: snap);
      unawaited(_syncMenuBarSummary(snap));
    }
    // Cheap compare; writes only after a QR pairing (or migration) adds a phone.
    unawaited(_persistTrustedPhones());
    final peerLenses = ref.read(bridgeClientProvider).readPeerLenses();
    if (peerLenses.isNotEmpty && !listEquals(peerLenses, state.lenses)) {
      state = state.copyWith(lenses: peerLenses);
    }
    if (snap.phase.isStreaming && state.previewTextureId <= 0) {
      unawaited(_ensurePreviewTextureId());
    }
  }

  Future<void> _ensurePreviewTextureId() async {
    final id = await ref.read(macNativeClientProvider).getPreviewTextureId();
    if (id > 0 && id != state.previewTextureId) {
      state = state.copyWith(previewTextureId: id);
    }
  }

  /// Re-scans attached Samsung, Redmi, and Android USB/ADB devices.
  Future<void> refreshUsbDevices() async {
    final devices = await ref.read(bridgeClientProvider).scanUsbAndAdbDevices();
    final integration = await ref
        .read(macNativeClientProvider)
        .getSystemIntegrationStatus();
    state = state.copyWith(usbDevices: devices, integrationStatus: integration);
  }

  /// Generates a fresh 5-minute `Noise_XXpsk3` QR pairing ticket using the
  /// Mac's current LAN IPv4 addresses.
  Future<void> regenerateQrTicket() async {
    final integration = await ref
        .read(macNativeClientProvider)
        .getSystemIntegrationStatus();
    final ticket = ref
        .read(bridgeClientProvider)
        .createQrTicket(integration.localIpv4Addresses);
    state = state.copyWith(
      integrationStatus: integration,
      qrTicket: ticket,
      statusBanner: 'Generated fresh 5-minute encrypted QR pairing ticket.',
    );
  }

  /// Switches the active optical lens (`0.5x`, `1x`, `2x`, `3x`).
  void selectOpticalLens(CameraLensInfo lens) {
    final bridge = ref.read(bridgeClientProvider);
    bridge.selectLens(lens);
    state = state.copyWith(telemetry: bridge.readTelemetry());
  }

  /// Adjusts camera exposure compensation (`-2.0 .. +2.0 EV`).
  void setExposureEv(double evOffset) {
    final clamped = evOffset.clamp(-2.0, 2.0);
    final bridge = ref.read(bridgeClientProvider);
    bridge.setExposureEv(clamped);
    state = state.copyWith(telemetry: bridge.readTelemetry());
  }

  /// Toggles the Android phone's rear LED flash torch.
  void toggleTorch() {
    final bridge = ref.read(bridgeClientProvider);
    final next = !state.telemetry.torchEnabled;
    bridge.setTorchEnabled(enabled: next);
    state = state.copyWith(telemetry: bridge.readTelemetry());
  }

  /// Remotely toggles `#000000` OLED Blackout Dock mode on the Android phone.
  void toggleOledBlackout() {
    final bridge = ref.read(bridgeClientProvider);
    final next = !state.telemetry.oledBlackoutEnabled;
    bridge.setOledBlackout(enabled: next);
    state = state.copyWith(telemetry: bridge.readTelemetry());
  }

  /// Updates Mac-side Apple Neural Engine / Metal Continuity video effects.
  Future<void> updateEffects(VideoEffectsConfig next) async {
    final prevDeskView = state.effects.deskView;
    final prevTilt = state.effects.deskViewTiltDeg;
    state = state.copyWith(effects: next);

    final bridge = ref.read(bridgeClientProvider);
    if (next.deskView != prevDeskView ||
        (next.deskView && next.deskViewTiltDeg != prevTilt)) {
      bridge.setDeskView(enabled: next.deskView, tiltDeg: next.deskViewTiltDeg);
      state = state.copyWith(telemetry: bridge.readTelemetry());
    }

    await ref.read(macNativeClientProvider).updateContinuityEffects(next);
    await _persistEffects(next);
  }

  /// Requests `sysextd` activation for `LensBridge CameraExtension`.
  Future<void> activateCameraExtension() async {
    final native = ref.read(macNativeClientProvider);
    final msg = await native.activateCameraExtension();
    final integration = await native.getSystemIntegrationStatus();
    state = state.copyWith(integrationStatus: integration, statusBanner: msg);
  }

  /// Opens macOS System Settings -> Login Items & Extensions.
  Future<void> openExtensionSettings() =>
      ref.read(macNativeClientProvider).openSystemExtensionSettings();

  /// Installs the optional `LensBridgeAudio.driver` CoreAudio HAL virtual mic.
  Future<void> installVirtualMicrophone() async {
    final native = ref.read(macNativeClientProvider);
    final (_, msg) = await native.installVirtualMicrophoneDriver();
    final integration = await native.getSystemIntegrationStatus();
    state = state.copyWith(integrationStatus: integration, statusBanner: msg);
  }

  /// Toggles the 30fps `IOSurface` diagnostic pattern into local preview &
  /// `CMIOExtension` Sink.
  Future<void> toggleDiagnosticPattern() async {
    final next = !state.diagnosticFeedEnabled;
    final native = ref.read(macNativeClientProvider);
    var texId = state.previewTextureId;
    if (next && texId <= 0) {
      texId = await native.getPreviewTextureId();
    }
    await native.setDiagnosticTestPattern(enabled: next);
    state = state.copyWith(
      previewTextureId: texId,
      diagnosticFeedEnabled: next,
      statusBanner: next
          ? 'Streaming 30fps IOSurface diagnostic feed to LensBridge Camera.'
          : 'Stopped diagnostic studio feed.',
    );
  }

  /// Toggles between full Studio window layout and compact Menu Bar sizing.
  Future<void> setCompactWindowMode({required bool compact}) async {
    state = state.copyWith(compactWindowMode: compact);
    await ref
        .read(macNativeClientProvider)
        .setCompactWindowMode(compact: compact);
  }
}
