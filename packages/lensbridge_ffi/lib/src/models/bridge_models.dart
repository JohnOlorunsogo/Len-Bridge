import 'dart:convert';

import 'package:meta/meta.dart';

/// Physical or wireless transport carrying LensBridge Continuity media.
enum ConnectionTransport {
  /// Zero-ADB Android Open Accessory 2.0 USB bulk pipe.
  usbAoa('USB AOA 2.0'),

  /// Pure-Rust direct ADB USB multiplexer pipe.
  usbAdb('USB ADB Direct'),

  /// USB CDC-NCM Ethernet link.
  usbNcm('USB CDC-NCM'),

  /// Low-latency 5 GHz Wi-Fi UDP (`DSCP CS4`).
  wifi5Ghz('Wi-Fi 5 GHz'),

  /// Fallback 2.4 GHz Wi-Fi UDP.
  wifi24Ghz('Wi-Fi 2.4 GHz'),

  /// Connected LAN endpoint awaiting classification.
  connectedLan('Connected LAN'),

  /// Idle / standby with zero active transport.
  standby('Standby');

  /// Creates a transport enum with its display label.
  const ConnectionTransport(this.label);

  /// Human-readable transport badge label.
  final String label;

  /// Parses a wire/FFI transport label into a [ConnectionTransport].
  static ConnectionTransport fromLabel(String raw) {
    for (final value in ConnectionTransport.values) {
      if (value.label.toLowerCase() == raw.toLowerCase() ||
          value.name.toLowerCase() == raw.toLowerCase()) {
        return value;
      }
    }
    if (raw.toLowerCase().contains('usb')) {
      return ConnectionTransport.usbAoa;
    }
    return ConnectionTransport.standby;
  }

  /// Whether this transport uses a physical USB cable.
  bool get isWired => switch (this) {
    ConnectionTransport.usbAoa ||
    ConnectionTransport.usbAdb ||
    ConnectionTransport.usbNcm => true,
    _ => false,
  };
}

/// High-level lifecycle phase of a Continuity Camera session.
enum ContinuityPhase {
  /// Unpaired or out of range (`0 W` camera drain).
  idle,

  /// Paired and armed via USB, BLE lid-mount gyro, or OLED Dock (`0 W` sensor).
  armed,

  /// Performing `Noise_XXpsk3` or `Noise_IK` handshake and format setup.
  negotiating,

  /// Actively streaming media over wired USB.
  streamingUsb,

  /// Actively streaming media over Wi-Fi UDP.
  streamingWifi,

  /// Performing sub-second USB-to-Wi-Fi hot handover mid-call.
  failoverHandover;

  /// Parses a snake_case or camelCase FFI string into a [ContinuityPhase].
  static ContinuityPhase fromWire(String raw) => switch (raw) {
    'armed' => ContinuityPhase.armed,
    'negotiating' => ContinuityPhase.negotiating,
    'streaming_usb' || 'streamingUsb' => ContinuityPhase.streamingUsb,
    'streaming_wifi' || 'streamingWifi' => ContinuityPhase.streamingWifi,
    'failover_handover' ||
    'failoverHandover' => ContinuityPhase.failoverHandover,
    _ => ContinuityPhase.idle,
  };

  /// Whether video frames are actively flowing or handing over.
  bool get isStreaming => switch (this) {
    ContinuityPhase.streamingUsb ||
    ContinuityPhase.streamingWifi ||
    ContinuityPhase.failoverHandover => true,
    _ => false,
  };
}

/// Immutable record of a cryptographically pinned peer device.
@immutable
class PairedDevice {
  /// Creates an immutable [PairedDevice].
  const PairedDevice({
    required this.id,
    required this.name,
    required this.publicKeyB64,
    required this.fingerprint,
    required this.lastHostIp,
    required this.controlPort,
    this.manufacturer = 'Android',
    this.model = 'Phone',
  });

  /// Deserializes a [PairedDevice] from a JSON map.
  factory PairedDevice.fromJson(Map<String, Object?> json) => PairedDevice(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? 'Android Camera',
    publicKeyB64: json['publicKeyB64'] as String? ?? '',
    fingerprint: json['fingerprint'] as String? ?? '',
    lastHostIp: json['lastHostIp'] as String? ?? '127.0.0.1',
    controlPort: (json['controlPort'] as num?)?.toInt() ?? 55501,
    manufacturer: json['manufacturer'] as String? ?? 'Android',
    model: json['model'] as String? ?? 'Phone',
  );

  /// Parses a serialized JSON string into a [PairedDevice].
  factory PairedDevice.fromJsonString(String source) =>
      PairedDevice.fromJson(jsonDecode(source) as Map<String, Object?>);

  /// Unique stable identifier of the peer.
  final String id;

  /// User-facing device name (e.g., `Galaxy S24` or `Redmi Note 13 Pro`).
  final String name;

  /// Base64URL-encoded 32-byte X25519 static public key.
  final String publicKeyB64;

  /// Short 8-hex-character SHA-256 public key fingerprint.
  final String fingerprint;

  /// Last reachable IPv4/IPv6 address on LAN or USB-NCM.
  final String lastHostIp;

  /// Reliable TCP control port.
  final int controlPort;

  /// Android OEM manufacturer (`Samsung`, `Xiaomi`, `Google`, etc.).
  final String manufacturer;

  /// Hardware model name.
  final String model;

  /// Serializes this [PairedDevice] into a JSON map.
  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'name': name,
    'publicKeyB64': publicKeyB64,
    'fingerprint': fingerprint,
    'lastHostIp': lastHostIp,
    'controlPort': controlPort,
    'manufacturer': manufacturer,
    'model': model,
  };

  /// Encodes this [PairedDevice] as a JSON string.
  String toJsonString() => jsonEncode(toJson());

  /// Returns a copy with selected fields replaced.
  PairedDevice copyWith({
    String? id,
    String? name,
    String? publicKeyB64,
    String? fingerprint,
    String? lastHostIp,
    int? controlPort,
    String? manufacturer,
    String? model,
  }) => PairedDevice(
    id: id ?? this.id,
    name: name ?? this.name,
    publicKeyB64: publicKeyB64 ?? this.publicKeyB64,
    fingerprint: fingerprint ?? this.fingerprint,
    lastHostIp: lastHostIp ?? this.lastHostIp,
    controlPort: controlPort ?? this.controlPort,
    manufacturer: manufacturer ?? this.manufacturer,
    model: model ?? this.model,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PairedDevice &&
          other.id == id &&
          other.name == name &&
          other.publicKeyB64 == publicKeyB64 &&
          other.fingerprint == fingerprint &&
          other.lastHostIp == lastHostIp &&
          other.controlPort == controlPort &&
          other.manufacturer == manufacturer &&
          other.model == model;

  @override
  int get hashCode => Object.hash(
    id,
    name,
    publicKeyB64,
    fingerprint,
    lastHostIp,
    controlPort,
    manufacturer,
    model,
  );
}

/// Immutable descriptor of an optical lens preset on the Android phone.
@immutable
class CameraLensInfo {
  /// Creates an immutable [CameraLensInfo].
  const CameraLensInfo({
    required this.lensId,
    required this.label,
    required this.zoomRatio,
    this.isUltraWide = false,
    this.isTelephoto = false,
    this.supports60Fps = true,
  });

  /// Deserializes a [CameraLensInfo] from a JSON map.
  factory CameraLensInfo.fromJson(Map<String, Object?> json) => CameraLensInfo(
    lensId: json['lensId'] as String? ?? '0',
    label: json['label'] as String? ?? '1x',
    zoomRatio: (json['zoomRatio'] as num?)?.toDouble() ?? 1.0,
    isUltraWide: json['isUltraWide'] as bool? ?? false,
    isTelephoto: json['isTelephoto'] as bool? ?? false,
    supports60Fps: json['supports60Fps'] as bool? ?? true,
  );

  /// Camera2 logical or physical camera ID.
  final String lensId;

  /// Compact optical zoom label (`0.5x`, `1x`, `2x`, `3x`).
  final String label;

  /// Target `CONTROL_ZOOM_RATIO` multiplier.
  final double zoomRatio;

  /// True for ultra-wide (`<= 0.6x`) lenses used by Desk View.
  final bool isUltraWide;

  /// True for optical telephoto (`>= 2.0x`) lenses.
  final bool isTelephoto;

  /// Whether this lens supports locked 60fps video capture.
  final bool supports60Fps;

  /// Default Samsung / Redmi multi-camera optical preset list.
  static const List<CameraLensInfo> standardPresets = <CameraLensInfo>[
    CameraLensInfo(
      lensId: '0',
      label: '0.5x',
      zoomRatio: 0.5,
      isUltraWide: true,
    ),
    CameraLensInfo(lensId: '0', label: '1x', zoomRatio: 1.0),
    CameraLensInfo(lensId: '0', label: '2x', zoomRatio: 2.0, isTelephoto: true),
    CameraLensInfo(lensId: '0', label: '3x', zoomRatio: 3.0, isTelephoto: true),
  ];

  /// Serializes this [CameraLensInfo] into a JSON map.
  Map<String, Object?> toJson() => <String, Object?>{
    'lensId': lensId,
    'label': label,
    'zoomRatio': zoomRatio,
    'isUltraWide': isUltraWide,
    'isTelephoto': isTelephoto,
    'supports60Fps': supports60Fps,
  };

  /// Returns a copy with selected fields replaced.
  CameraLensInfo copyWith({
    String? lensId,
    String? label,
    double? zoomRatio,
    bool? isUltraWide,
    bool? isTelephoto,
    bool? supports60Fps,
  }) => CameraLensInfo(
    lensId: lensId ?? this.lensId,
    label: label ?? this.label,
    zoomRatio: zoomRatio ?? this.zoomRatio,
    isUltraWide: isUltraWide ?? this.isUltraWide,
    isTelephoto: isTelephoto ?? this.isTelephoto,
    supports60Fps: supports60Fps ?? this.supports60Fps,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CameraLensInfo &&
          other.lensId == lensId &&
          other.label == label &&
          other.zoomRatio == zoomRatio &&
          other.isUltraWide == isUltraWide &&
          other.isTelephoto == isTelephoto &&
          other.supports60Fps == supports60Fps;

  @override
  int get hashCode => Object.hash(
    lensId,
    label,
    zoomRatio,
    isUltraWide,
    isTelephoto,
    supports60Fps,
  );
}

/// Immutable capture & encoder configuration negotiated between macOS and Android.
@immutable
class StreamConfig {
  /// Creates an immutable [StreamConfig].
  const StreamConfig({
    this.width = 1920,
    this.height = 1080,
    this.fps = 60,
    this.bitrateKbps = 12000,
    this.useHevc = true,
    this.enableAudio = true,
    this.enableXorFec = true,
  });

  /// Deserializes a [StreamConfig] from a JSON map.
  factory StreamConfig.fromJson(Map<String, Object?> json) => StreamConfig(
    width: (json['width'] as num?)?.toInt() ?? 1920,
    height: (json['height'] as num?)?.toInt() ?? 1080,
    fps: (json['fps'] as num?)?.toInt() ?? 60,
    bitrateKbps: (json['bitrateKbps'] as num?)?.toInt() ?? 12000,
    useHevc: json['useHevc'] as bool? ?? true,
    enableAudio: json['enableAudio'] as bool? ?? true,
    enableXorFec: json['enableXorFec'] as bool? ?? true,
  );

  /// Horizontal pixel dimension.
  final int width;

  /// Vertical pixel dimension.
  final int height;

  /// Target locked frames per second.
  final int fps;

  /// Target video encoder bitrate in kilobits per second.
  final int bitrateKbps;

  /// True for hardware HEVC (`H.265`), false for hardware AVC (`H.264`).
  final bool useHevc;

  /// Whether 48 kHz low-latency Opus virtual microphone streaming is enabled.
  final bool enableAudio;

  /// Whether 1-packet XOR parity FEC is active.
  final bool enableXorFec;

  /// Compact display summary (e.g., `1080p60 HEVC`).
  String get summaryLabel {
    final res = switch (height) {
      >= 2160 => '4K',
      >= 1080 => '1080p',
      _ => '720p',
    };
    final codec = useHevc ? 'HEVC' : 'H.264';
    return '$res$fps $codec';
  }

  /// Serializes this [StreamConfig] into a JSON map.
  Map<String, Object?> toJson() => <String, Object?>{
    'width': width,
    'height': height,
    'fps': fps,
    'bitrateKbps': bitrateKbps,
    'useHevc': useHevc,
    'enableAudio': enableAudio,
    'enableXorFec': enableXorFec,
  };

  /// Returns a copy with selected fields replaced.
  StreamConfig copyWith({
    int? width,
    int? height,
    int? fps,
    int? bitrateKbps,
    bool? useHevc,
    bool? enableAudio,
    bool? enableXorFec,
  }) => StreamConfig(
    width: width ?? this.width,
    height: height ?? this.height,
    fps: fps ?? this.fps,
    bitrateKbps: bitrateKbps ?? this.bitrateKbps,
    useHevc: useHevc ?? this.useHevc,
    enableAudio: enableAudio ?? this.enableAudio,
    enableXorFec: enableXorFec ?? this.enableXorFec,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StreamConfig &&
          other.width == width &&
          other.height == height &&
          other.fps == fps &&
          other.bitrateKbps == bitrateKbps &&
          other.useHevc == useHevc &&
          other.enableAudio == enableAudio &&
          other.enableXorFec == enableXorFec;

  @override
  int get hashCode => Object.hash(
    width,
    height,
    fps,
    bitrateKbps,
    useHevc,
    enableAudio,
    enableXorFec,
  );
}

/// Immutable configuration of Mac-side Apple Neural Engine & Metal Continuity effects.
@immutable
class VideoEffectsConfig {
  /// Creates an immutable [VideoEffectsConfig].
  const VideoEffectsConfig({
    this.portraitBokeh = false,
    this.portraitBlurStrength = 0.65,
    this.studioLight = false,
    this.studioLightIntensity = 0.55,
    this.centerStage = false,
    this.deskView = false,
    this.deskViewTiltDeg = 28.0,
    this.superResolution4k = false,
    this.mirrorHorizontal = false,
  });

  /// Deserializes a [VideoEffectsConfig] from a JSON map.
  factory VideoEffectsConfig.fromJson(Map<String, Object?> json) =>
      VideoEffectsConfig(
        portraitBokeh: json['portraitBokeh'] as bool? ?? false,
        portraitBlurStrength:
            (json['portraitBlurStrength'] as num?)?.toDouble() ?? 0.65,
        studioLight: json['studioLight'] as bool? ?? false,
        studioLightIntensity:
            (json['studioLightIntensity'] as num?)?.toDouble() ?? 0.55,
        centerStage: json['centerStage'] as bool? ?? false,
        deskView: json['deskView'] as bool? ?? false,
        deskViewTiltDeg: (json['deskViewTiltDeg'] as num?)?.toDouble() ?? 28.0,
        superResolution4k: json['superResolution4k'] as bool? ?? false,
        mirrorHorizontal: json['mirrorHorizontal'] as bool? ?? false,
      );

  /// Apple Vision person segmentation + variable depth bokeh.
  final bool portraitBokeh;

  /// Normalized bokeh strength (`0.0 .. 1.0`).
  final double portraitBlurStrength;

  /// Subject face-contour illumination & background dimming.
  final bool studioLight;

  /// Normalized Studio Light intensity (`0.0 .. 1.0`).
  final double studioLightIntensity;

  /// 15 Hz Apple Vision face-tracking critically damped pan/zoom crop.
  final bool centerStage;

  /// `0.5x` ultra-wide `CIPerspectiveCorrection` top-down desk warp.
  final bool deskView;

  /// Desk View perspective homography tilt angle in degrees (`10 .. 45`).
  final double deskViewTiltDeg;

  /// Two-tier `VTLowLatencySuperResolutionScaler` + `MetalFX` 4K spatial upscale.
  final bool superResolution4k;

  /// Horizontal selfie-style preview flip.
  final bool mirrorHorizontal;

  /// Serializes this [VideoEffectsConfig] into a JSON map.
  Map<String, Object?> toJson() => <String, Object?>{
    'portraitBokeh': portraitBokeh,
    'portraitBlurStrength': portraitBlurStrength,
    'studioLight': studioLight,
    'studioLightIntensity': studioLightIntensity,
    'centerStage': centerStage,
    'deskView': deskView,
    'deskViewTiltDeg': deskViewTiltDeg,
    'superResolution4k': superResolution4k,
    'mirrorHorizontal': mirrorHorizontal,
  };

  /// Returns a copy with selected fields replaced.
  VideoEffectsConfig copyWith({
    bool? portraitBokeh,
    double? portraitBlurStrength,
    bool? studioLight,
    double? studioLightIntensity,
    bool? centerStage,
    bool? deskView,
    double? deskViewTiltDeg,
    bool? superResolution4k,
    bool? mirrorHorizontal,
  }) => VideoEffectsConfig(
    portraitBokeh: portraitBokeh ?? this.portraitBokeh,
    portraitBlurStrength: portraitBlurStrength ?? this.portraitBlurStrength,
    studioLight: studioLight ?? this.studioLight,
    studioLightIntensity: studioLightIntensity ?? this.studioLightIntensity,
    centerStage: centerStage ?? this.centerStage,
    deskView: deskView ?? this.deskView,
    deskViewTiltDeg: deskViewTiltDeg ?? this.deskViewTiltDeg,
    superResolution4k: superResolution4k ?? this.superResolution4k,
    mirrorHorizontal: mirrorHorizontal ?? this.mirrorHorizontal,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is VideoEffectsConfig &&
          other.portraitBokeh == portraitBokeh &&
          other.portraitBlurStrength == portraitBlurStrength &&
          other.studioLight == studioLight &&
          other.studioLightIntensity == studioLightIntensity &&
          other.centerStage == centerStage &&
          other.deskView == deskView &&
          other.deskViewTiltDeg == deskViewTiltDeg &&
          other.superResolution4k == superResolution4k &&
          other.mirrorHorizontal == mirrorHorizontal;

  @override
  int get hashCode => Object.hash(
    portraitBokeh,
    portraitBlurStrength,
    studioLight,
    studioLightIntensity,
    centerStage,
    deskView,
    deskViewTiltDeg,
    superResolution4k,
    mirrorHorizontal,
  );
}

/// Immutable real-time session and hardware telemetry snapshot.
@immutable
class TelemetrySnapshot {
  /// Creates an immutable [TelemetrySnapshot].
  const TelemetrySnapshot({
    this.phase = ContinuityPhase.idle,
    this.pairedDeviceName,
    this.transport = ConnectionTransport.standby,
    this.cmioConsumerCount = 0,
    this.requestedWidth = 1920,
    this.requestedHeight = 1080,
    this.requestedFps = 60,
    this.bitrateKbps = 10000,
    this.encodedFps = 0.0,
    this.receivedFps = 0.0,
    this.rttMs = 0.0,
    this.packetLossPercent = 0.0,
    this.batteryPercent = 100,
    this.isCharging = false,
    this.thermalState = 'nominal',
    this.activeLensId = '0',
    this.activeZoomRatio = 1.0,
    this.exposureEv = 0.0,
    this.torchEnabled = false,
    this.deskViewEnabled = false,
    this.oledBlackoutEnabled = false,
    this.stationaryMountActive = false,
  });

  /// Deserializes a [TelemetrySnapshot] from a JSON map.
  factory TelemetrySnapshot.fromJson(Map<String, Object?> json) =>
      TelemetrySnapshot(
        phase: ContinuityPhase.fromWire(json['phase'] as String? ?? 'idle'),
        pairedDeviceName: json['pairedDeviceName'] as String?,
        transport: ConnectionTransport.fromLabel(
          json['transport'] as String? ?? 'Standby',
        ),
        cmioConsumerCount: (json['cmioConsumerCount'] as num?)?.toInt() ?? 0,
        requestedWidth: (json['requestedWidth'] as num?)?.toInt() ?? 1920,
        requestedHeight: (json['requestedHeight'] as num?)?.toInt() ?? 1080,
        requestedFps: (json['requestedFps'] as num?)?.toInt() ?? 60,
        bitrateKbps: (json['bitrateKbps'] as num?)?.toInt() ?? 10000,
        encodedFps: (json['encodedFps'] as num?)?.toDouble() ?? 0.0,
        receivedFps: (json['receivedFps'] as num?)?.toDouble() ?? 0.0,
        rttMs: (json['rttMs'] as num?)?.toDouble() ?? 0.0,
        packetLossPercent:
            (json['packetLossPercent'] as num?)?.toDouble() ?? 0.0,
        batteryPercent: (json['batteryPercent'] as num?)?.toInt() ?? 100,
        isCharging: json['isCharging'] as bool? ?? false,
        thermalState: json['thermalState'] as String? ?? 'nominal',
        activeLensId: json['activeLensId'] as String? ?? '0',
        activeZoomRatio: (json['activeZoomRatio'] as num?)?.toDouble() ?? 1.0,
        exposureEv: (json['exposureEv'] as num?)?.toDouble() ?? 0.0,
        torchEnabled: json['torchEnabled'] as bool? ?? false,
        deskViewEnabled: json['deskViewEnabled'] as bool? ?? false,
        oledBlackoutEnabled: json['oledBlackoutEnabled'] as bool? ?? false,
        stationaryMountActive: json['stationaryMountActive'] as bool? ?? false,
      );

  /// Current Continuity lifecycle phase.
  final ContinuityPhase phase;

  /// Connected or pinned peer device display name, if paired.
  final String? pairedDeviceName;

  /// Active physical or wireless transport.
  final ConnectionTransport transport;

  /// Number of macOS apps (`Zoom`, `FaceTime`, `Meet`) reading `"LensBridge Camera"`.
  final int cmioConsumerCount;

  /// Active consumer requested width.
  final int requestedWidth;

  /// Active consumer requested height.
  final int requestedHeight;

  /// Active consumer requested frame rate.
  final int requestedFps;

  /// Current target bitrate in `kbps`.
  final int bitrateKbps;

  /// Frame rate of the Android hardware encoder (as reported by the phone).
  final double encodedFps;

  /// Frame rate the Mac actually receives and decodes (`0` on Android).
  ///
  /// Use this, not [encodedFps], to tell whether video is reaching the Mac.
  final double receivedFps;

  /// Round-trip latency in milliseconds.
  final double rttMs;

  /// Packet loss percentage (`0.0 .. 100.0`).
  final double packetLossPercent;

  /// Android battery charge (`0 .. 100`).
  final int batteryPercent;

  /// Whether Android phone is currently charging via USB/MagSafe.
  final bool isCharging;

  /// Android thermal level (`nominal`, `light`, `moderate`, `severe`, `critical`).
  final String thermalState;

  /// Active Android camera ID.
  final String activeLensId;

  /// Active zoom multiplier (`0.5 .. 10.0`).
  final double activeZoomRatio;

  /// Exposure compensation EV offset (`-2.0 .. +2.0`).
  final double exposureEv;

  /// Whether rear LED flash torch is illuminated.
  final bool torchEnabled;

  /// Whether Continuity Desk View warp is active.
  final bool deskViewEnabled;

  /// Whether `#000000` OLED Blackout Dock mode is active on Android.
  final bool oledBlackoutEnabled;

  /// Whether Android gyro/gravity sensor detects stationary landscape lid mounting.
  final bool stationaryMountActive;

  /// Target bitrate formatted in megabits per second (`e.g. 12.0`).
  double get bitrateMbps => bitrateKbps / 1000.0;

  /// Serializes this [TelemetrySnapshot] into a JSON map.
  Map<String, Object?> toJson() => <String, Object?>{
    'phase': phase.name,
    'pairedDeviceName': pairedDeviceName,
    'transport': transport.label,
    'cmioConsumerCount': cmioConsumerCount,
    'requestedWidth': requestedWidth,
    'requestedHeight': requestedHeight,
    'requestedFps': requestedFps,
    'bitrateKbps': bitrateKbps,
    'encodedFps': encodedFps,
    'receivedFps': receivedFps,
    'rttMs': rttMs,
    'packetLossPercent': packetLossPercent,
    'batteryPercent': batteryPercent,
    'isCharging': isCharging,
    'thermalState': thermalState,
    'activeLensId': activeLensId,
    'activeZoomRatio': activeZoomRatio,
    'exposureEv': exposureEv,
    'torchEnabled': torchEnabled,
    'deskViewEnabled': deskViewEnabled,
    'oledBlackoutEnabled': oledBlackoutEnabled,
    'stationaryMountActive': stationaryMountActive,
  };

  /// Returns a copy with selected fields replaced.
  TelemetrySnapshot copyWith({
    ContinuityPhase? phase,
    String? pairedDeviceName,
    ConnectionTransport? transport,
    int? cmioConsumerCount,
    int? requestedWidth,
    int? requestedHeight,
    int? requestedFps,
    int? bitrateKbps,
    double? encodedFps,
    double? receivedFps,
    double? rttMs,
    double? packetLossPercent,
    int? batteryPercent,
    bool? isCharging,
    String? thermalState,
    String? activeLensId,
    double? activeZoomRatio,
    double? exposureEv,
    bool? torchEnabled,
    bool? deskViewEnabled,
    bool? oledBlackoutEnabled,
    bool? stationaryMountActive,
  }) => TelemetrySnapshot(
    phase: phase ?? this.phase,
    pairedDeviceName: pairedDeviceName ?? this.pairedDeviceName,
    transport: transport ?? this.transport,
    cmioConsumerCount: cmioConsumerCount ?? this.cmioConsumerCount,
    requestedWidth: requestedWidth ?? this.requestedWidth,
    requestedHeight: requestedHeight ?? this.requestedHeight,
    requestedFps: requestedFps ?? this.requestedFps,
    bitrateKbps: bitrateKbps ?? this.bitrateKbps,
    encodedFps: encodedFps ?? this.encodedFps,
    receivedFps: receivedFps ?? this.receivedFps,
    rttMs: rttMs ?? this.rttMs,
    packetLossPercent: packetLossPercent ?? this.packetLossPercent,
    batteryPercent: batteryPercent ?? this.batteryPercent,
    isCharging: isCharging ?? this.isCharging,
    thermalState: thermalState ?? this.thermalState,
    activeLensId: activeLensId ?? this.activeLensId,
    activeZoomRatio: activeZoomRatio ?? this.activeZoomRatio,
    exposureEv: exposureEv ?? this.exposureEv,
    torchEnabled: torchEnabled ?? this.torchEnabled,
    deskViewEnabled: deskViewEnabled ?? this.deskViewEnabled,
    oledBlackoutEnabled: oledBlackoutEnabled ?? this.oledBlackoutEnabled,
    stationaryMountActive: stationaryMountActive ?? this.stationaryMountActive,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TelemetrySnapshot &&
          other.phase == phase &&
          other.pairedDeviceName == pairedDeviceName &&
          other.transport == transport &&
          other.cmioConsumerCount == cmioConsumerCount &&
          other.requestedWidth == requestedWidth &&
          other.requestedHeight == requestedHeight &&
          other.requestedFps == requestedFps &&
          other.bitrateKbps == bitrateKbps &&
          other.encodedFps == encodedFps &&
          other.receivedFps == receivedFps &&
          other.rttMs == rttMs &&
          other.packetLossPercent == packetLossPercent &&
          other.batteryPercent == batteryPercent &&
          other.isCharging == isCharging &&
          other.thermalState == thermalState &&
          other.activeLensId == activeLensId &&
          other.activeZoomRatio == activeZoomRatio &&
          other.exposureEv == exposureEv &&
          other.torchEnabled == torchEnabled &&
          other.deskViewEnabled == deskViewEnabled &&
          other.oledBlackoutEnabled == oledBlackoutEnabled &&
          other.stationaryMountActive == stationaryMountActive;

  @override
  int get hashCode => Object.hashAll(<Object?>[
    phase,
    pairedDeviceName,
    transport,
    cmioConsumerCount,
    requestedWidth,
    requestedHeight,
    requestedFps,
    bitrateKbps,
    encodedFps,
    receivedFps,
    rttMs,
    packetLossPercent,
    batteryPercent,
    isCharging,
    thermalState,
    activeLensId,
    activeZoomRatio,
    exposureEv,
    torchEnabled,
    deskViewEnabled,
    oledBlackoutEnabled,
    stationaryMountActive,
  ]);
}
