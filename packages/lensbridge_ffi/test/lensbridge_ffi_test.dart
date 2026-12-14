import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';

void main() {
  group('Immutable domain models serialization and value equality', () {
    test('PairedDevice roundtrips JSON and supports copyWith', () {
      const device = PairedDevice(
        id: 'redmi-13',
        name: 'Redmi Note 13 Pro',
        publicKeyB64: 'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB',
        fingerprint: 'cafebabe',
        lastHostIp: '192.168.1.24',
        controlPort: 55501,
        manufacturer: 'Xiaomi',
        model: '2312DRA50G',
      );
      final encoded = device.toJsonString();
      final decoded = PairedDevice.fromJsonString(encoded);
      expect(decoded, equals(device));
      expect(decoded.hashCode, equals(device.hashCode));
      expect(
        device.copyWith(lastHostIp: '192.168.42.129').lastHostIp,
        equals('192.168.42.129'),
      );
    });

    test(
      'StreamConfig, VideoEffectsConfig, and TelemetrySnapshot roundtrip',
      () {
        const cfg = StreamConfig(
          width: 3840,
          height: 2160,
          fps: 60,
          bitrateKbps: 18000,
        );
        expect(cfg.summaryLabel, equals('4K60 HEVC'));
        expect(StreamConfig.fromJson(cfg.toJson()), equals(cfg));

        const fx = VideoEffectsConfig(
          portraitBokeh: true,
          studioLight: true,
          centerStage: true,
          deskView: true,
          superResolution4k: true,
        );
        expect(VideoEffectsConfig.fromJson(fx.toJson()), equals(fx));

        const snap = TelemetrySnapshot(
          phase: ContinuityPhase.streamingUsb,
          pairedDeviceName: 'Galaxy S24',
          transport: ConnectionTransport.usbAoa,
          cmioConsumerCount: 2,
          bitrateKbps: 15500,
          encodedFps: 59.94,
          rttMs: 1.4,
          batteryPercent: 88,
          isCharging: true,
        );
        expect(TelemetrySnapshot.fromJson(snap.toJson()), equals(snap));
        expect(snap.bitrateMbps, closeTo(15.5, 0.001));
        expect(snap.transport.isWired, isTrue);
        expect(snap.phase.isStreaming, isTrue);
      },
    );
  });

  group('Live Dart <-> Rust FFI dylib verification', () {
    test(
      'loads compiled liblensbridge_ffi.dylib and executes real Rust API',
      () async {
        final candidatePaths = <String>[
          '../../apps/macos_app/macos/RustLibs/liblensbridge_ffi.dylib',
          '../../rust/target/aarch64-apple-darwin/debug/liblensbridge_ffi.dylib',
          '../../rust/target/debug/liblensbridge_ffi.dylib',
        ];
        final existingPath = candidatePaths.cast<String?>().firstWhere(
          (p) => p != null && File(p).existsSync(),
          orElse: () => null,
        );
        expect(
          existingPath,
          isNotNull,
          reason:
              'Compiled macOS liblensbridge_ffi.dylib must exist for live FFI test',
        );

        await RustBridgeControllerClient.ensureInitialized(
          dylibPath: existingPath,
        );
        final client = RustBridgeControllerClient();
        expect(
          client.healthCheck(),
          equals('lensbridge-rust-core-v0.1.0-ready'),
        );

        final identity = await client.initNode(
          deviceName: 'Dart FFI Test Host',
          startHostListeners: false,
        );
        expect(identity.publicFingerprint.length, equals(8));

        final qr = client.createQrTicket(const <String>['192.168.1.50']);
        expect(qr.qrUri, startsWith('lensbridge://pair?d='));

        client.selectLens(CameraLensInfo.standardPresets.first);
        client.setTorchEnabled(enabled: true);
        final telemetry = client.readTelemetry();
        expect(telemetry.activeZoomRatio, closeTo(0.5, 0.01));
        expect(telemetry.torchEnabled, isTrue);
      },
    );
  });
}
