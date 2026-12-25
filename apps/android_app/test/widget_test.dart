import 'dart:convert';

import 'package:android_app/src/android_companion_app.dart';
import 'package:android_app/src/features/pairing/qr_pair_screen.dart';
import 'package:android_app/src/services/android_native_channel.dart';
import 'package:android_app/src/state/android_camera_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';

void main() {
  Widget buildTestApp({
    required FakeBridgeControllerClient bridge,
    required FakeAndroidNativeClient native,
    InMemoryAndroidSecureVault? vault,
    ThemeMode themeMode = ThemeMode.dark,
    String initialRoute = '/',
    double textScale = 1.0,
  }) {
    return ProviderScope(
      overrides: [
        androidBridgeClientProvider.overrideWithValue(bridge),
        androidNativeClientProvider.overrideWithValue(native),
        androidSecureVaultProvider.overrideWithValue(
          vault ?? InMemoryAndroidSecureVault(),
        ),
        enableAndroidTimersProvider.overrideWithValue(false),
        enableLiveQrCameraProvider.overrideWithValue(false),
      ],
      child: MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
        child: LensBridgeAndroidApp(
          themeMode: themeMode,
          initialRoute: initialRoute,
        ),
      ),
    );
  }

  testWidgets(
    'supports QR pairing into Android Keystore, lens switching, Redmi HyperOS '
    'readiness checklist, and OLED Blackout Dock long-press touch guard',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(430, 932));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final bridge = FakeBridgeControllerClient();
      final native = FakeAndroidNativeClient(
        status: const AndroidDeviceStatus(
          deviceModel: 'Redmi Note 13 Pro',
          manufacturer: 'Xiaomi',
          ignoringBatteryOptimizations: false,
        ),
      );
      final vault = InMemoryAndroidSecureVault();

      await tester.pumpWidget(
        buildTestApp(bridge: bridge, native: native, vault: vault),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('Redmi Note 13 Pro'), findsOneWidget);
      // The discovered lenses are published so the Mac can offer the same ones.
      expect(bridge.reportedLenses, isNotEmpty);
      expect(bridge.reportedLenses.map((l) => l.label), contains('0.5x'));

      // Switch to 0.5x Ultra-Wide lens and toggle Torch.
      await tester.ensureVisible(find.text('0.5x'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('0.5x'));
      await tester.pumpAndSettle();
      expect(bridge.readTelemetry().activeZoomRatio, closeTo(0.5, 0.01));
      expect(
        native.appliedCommands.any((c) => c.commandType == 'set_lens'),
        isTrue,
      );

      await tester.tap(find.text('Torch'));
      await tester.pumpAndSettle();
      expect(bridge.readTelemetry().torchEnabled, isTrue);

      // Lock the stream to landscape and turn it a quarter clockwise.
      await tester.ensureVisible(find.text('Landscape'));
      await tester.tap(find.text('Landscape'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Rotate 90°'));
      await tester.pumpAndSettle();
      expect(native.captureOrientations.last.encode(), 'landscape:1');
      expect(find.text('Rotated 90° clockwise'), findsOneWidget);
      expect(find.text('Always sends a wide picture.'), findsOneWidget);

      // Navigate to Setup and verify Xiaomi/Redmi HyperOS guidance renders.
      await tester.ensureVisible(find.byTooltip('Phone setup'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Phone setup'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Xiaomi / Redmi HyperOS'), findsOneWidget);
      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();

      // Navigate to Pair Mac, test invalid URI rejection, then valid QR URI.
      await tester.tap(find.byTooltip('Pair with a Mac'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'https://wrong.example');
      await tester.tap(find.text('Pair'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Invalid QR code'), findsOneWidget);

      await tester.enterText(
        find.byType(TextField),
        'lensbridge://pair?d=eyJ2ZXJzaW9uIjoxfQ',
      );
      await tester.tap(find.text('Pair'));
      await tester.pumpAndSettle();
      expect(await vault.read('lensbridge_pinned_mac_json_v1'), isNotNull);

      // Engage OLED Blackout Dock: normal tap must NOT unlock, long-press MUST!
      await tester.ensureVisible(find.text('Black out screen'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Black out screen'));
      await tester.pumpAndSettle();
      expect(native.blackoutWindowEnabled, isTrue);
      expect(find.text('Hold to wake screen'), findsOneWidget);

      // Short accidental tap should keep OLED Blackout locked.
      await tester.tap(find.text('Hold to wake screen'));
      await tester.pumpAndSettle();
      expect(native.blackoutWindowEnabled, isTrue);

      // Deliberate long-press unlocks OLED Blackout and restores preview.
      await tester.longPress(find.text('Hold to wake screen'));
      await tester.pumpAndSettle();
      expect(native.blackoutWindowEnabled, isFalse);
      expect(find.text('Black out screen'), findsOneWidget);
    },
  );

  testWidgets(
    'pins the IP that connected and the Mac fingerprint reported by Rust, '
    'and shows Reconnect when standby',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(430, 932));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      // The QR lists 169.254.1.5 / 192.168.1.42 / 127.0.0.1, but only the
      // second Mac interface answered: that one must be pinned.
      final bridge = FakeBridgeControllerClient(
        snapshot: const TelemetrySnapshot(phase: ContinuityPhase.idle),
        pairingResult: const QrPairingResult(
          hostPublicKeyB64: 'MacStaticKeyB64MacStaticKeyB64MacStaticKey0',
          hostFingerprint: '9f86d081',
          hostIp: '192.168.1.42',
          controlPort: 55519,
          hostName: 'Johns-MacBook-Pro',
        ),
      );
      final native = FakeAndroidNativeClient();
      final vault = InMemoryAndroidSecureVault();

      await tester.pumpWidget(
        buildTestApp(
          bridge: bridge,
          native: native,
          vault: vault,
          initialRoute: '/pair',
        ),
      );
      await tester.pumpAndSettle();

      final payload = jsonEncode(<String, Object>{
        'v': 1,
        'host_name': 'Johns-MacBook-Pro',
        'control_port': 55519,
        'candidate_ips': <String>['169.254.1.5', '192.168.1.42', '127.0.0.1'],
      });
      final encoded = base64Url
          .encode(utf8.encode(payload))
          .replaceAll('=', '');
      await tester.enterText(
        find.byType(TextField),
        'lensbridge://pair?d=$encoded',
      );
      await tester.tap(find.text('Pair'));
      await tester.pumpAndSettle();

      final savedRaw = await vault.read('lensbridge_pinned_mac_json_v1');
      expect(savedRaw, isNotNull);
      final pinned = PairedDevice.fromJsonString(savedRaw!);
      expect(pinned.lastHostIp, '192.168.1.42');
      expect(pinned.controlPort, 55519);
      expect(pinned.fingerprint, '9f86d081', reason: 'same as the Mac screen');
      expect(
        pinned.publicKeyB64,
        'MacStaticKeyB64MacStaticKeyB64MacStaticKey0',
      );
      expect(pinned.name, 'Johns-MacBook-Pro');

      // On returning to the viewfinder in Armed standby, Reconnect must be available.
      expect(find.text('Reconnect'), findsOneWidget);
    },
  );

  testWidgets('renders cleanly at 2.0x text scaling without overflow', (
    WidgetTester tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      buildTestApp(
        bridge: FakeBridgeControllerClient(),
        native: FakeAndroidNativeClient(),
        textScale: 2.0,
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
  });

  for (final mode in <ThemeMode>[ThemeMode.light, ThemeMode.dark]) {
    testWidgets(
      'meets WCAG contrast and tap-target guidelines in ${mode.name} theme',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(430, 960));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final handle = tester.ensureSemantics();
        try {
          await tester.pumpWidget(
            buildTestApp(
              bridge: FakeBridgeControllerClient(),
              native: FakeAndroidNativeClient(),
              themeMode: mode,
            ),
          );
          await tester.pumpAndSettle();

          await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
          await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
          await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
          await expectLater(tester, meetsGuideline(textContrastGuideline));
        } finally {
          handle.dispose();
        }
      },
    );
  }
}
