import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:macos_app/src/macos_studio_app.dart';
import 'package:macos_app/src/services/macos_native_channel.dart';
import 'package:macos_app/src/state/macos_studio_providers.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  Widget buildTestApp({
    required FakeBridgeControllerClient bridge,
    required FakeMacNativeHostClient native,
    ThemeMode themeMode = ThemeMode.dark,
    String initialRoute = '/',
    double textScale = 1.0,
  }) {
    return ProviderScope(
      overrides: [
        bridgeClientProvider.overrideWithValue(bridge),
        macNativeClientProvider.overrideWithValue(native),
        secureKeyVaultProvider.overrideWithValue(InMemoryKeyVault()),
        enableTelemetryTimerProvider.overrideWithValue(false),
      ],
      child: MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
        child: LensBridgeMacStudioApp(
          themeMode: themeMode,
          initialRoute: initialRoute,
        ),
      ),
    );
  }

  testWidgets(
    'navigates across Studio, Pair Phone, Desk View, Extensions, Diagnostics, '
    'and Menu Bar Mode while persisting hardware & ANE effect controls',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1040, 760));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final bridge = FakeBridgeControllerClient();
      final native = FakeMacNativeHostClient(
        initialStatus: const MacSystemIntegrationStatus(
          cameraExtensionStatus: 'bundled_ready',
          virtualMicInstalled: false,
          runningFromApplications: true,
          localIpv4Addresses: <String>['192.168.1.42'],
        ),
      );

      await tester.pumpWidget(buildTestApp(bridge: bridge, native: native));
      await tester.pumpAndSettle();

      expect(find.textContaining('Galaxy S24 Ultra'), findsWidgets);
      expect(find.text('60 fps'), findsOneWidget);

      // Select 0.5x Ultra-Wide lens and toggle Portrait Bokeh + Torch.
      await tester.ensureVisible(find.text('0.5x'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('0.5x'));
      await tester.pump();
      expect(bridge.readTelemetry().activeZoomRatio, closeTo(0.5, 0.01));

      await tester.ensureVisible(find.text('+0.5 EV'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('+0.5 EV'));
      await tester.pump();
      expect(bridge.readTelemetry().exposureEv, closeTo(0.5, 0.01));

      await tester.ensureVisible(find.text('Torch'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Torch'));
      await tester.pump();
      expect(bridge.readTelemetry().torchEnabled, isTrue);

      await tester.ensureVisible(find.text('Portrait blur'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Portrait blur'));
      await tester.pumpAndSettle();
      expect(native.lastEffects.portraitBokeh, isTrue);

      // Navigate to Pair Phone and verify Samsung & Redmi USB discovery + QR.
      await tester.tap(find.text('Pair phone'));
      await tester.pumpAndSettle();
      expect(find.text('Samsung Galaxy S24'), findsOneWidget);
      expect(find.text('Redmi Note 13 Pro'), findsOneWidget);

      // Navigate to Desk View and calibrate tilt to 34 degrees.
      await tester.tap(find.text('Desk View'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('34°'));
      await tester.pumpAndSettle();
      expect(native.lastEffects.deskView, isTrue);
      expect(native.lastEffects.deskViewTiltDeg, closeTo(34.0, 0.01));

      // Navigate to Extensions and activate CameraExtension + 1-click Mic.
      await tester.tap(find.text('Setup'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Turn on camera'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('On, and visible to video apps'),
        findsOneWidget,
      );

      await tester.tap(find.text('Install microphone'));
      await tester.pumpAndSettle();
      expect(find.text('Reinstall microphone'), findsOneWidget);

      // Navigate to Diagnostics and toggle synthetic IOSurface feed.
      await tester.tap(find.text('Diagnostics'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Test pattern'));
      await tester.pumpAndSettle();
      expect(native.diagnosticEnabled, isTrue);

      // Switch to Compact Menu Bar Mode and back to Full Studio.
      await tester.tap(find.text('Compact view'));
      await tester.pumpAndSettle();
      expect(native.compactMode, isTrue);
      expect(find.text('Full window'), findsOneWidget);

      await tester.tap(find.text('Full window'));
      await tester.pumpAndSettle();
      expect(native.compactMode, isFalse);
    },
  );

  testWidgets(
    'shows active phone connection in Pair Phone and honest provisioning status in Extensions',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1040, 1100));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final bridge = FakeBridgeControllerClient();
      final native = FakeMacNativeHostClient(
        initialStatus: const MacSystemIntegrationStatus(
          cameraExtensionStatus: 'needs_provisioning_profile',
          runningFromApplications: true,
          localIpv4Addresses: <String>['192.168.1.42'],
        ),
      );

      await tester.pumpWidget(buildTestApp(bridge: bridge, native: native));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Pair phone'));
      await tester.pumpAndSettle();
      expect(find.text('Connected phone'), findsOneWidget);
      // The sidebar names the phone too; check the connection card itself.
      expect(
        find.descendant(
          of: find.ancestor(
            of: find.text('Connected phone'),
            matching: find.byType(Card),
          ),
          matching: find.text('Galaxy S24 Ultra'),
        ),
        findsOneWidget,
      );
      expect(find.text('Open camera'), findsOneWidget);

      await tester.tap(find.text('Setup'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('A94Y64M4JL provisioning profile'),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'treats textureId 0 as unregistered and mounts Texture only for positive IDs',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1040, 1100));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final bridge = FakeBridgeControllerClient();
      final zeroTexNative = FakeMacNativeHostClient(previewTextureId: 0);
      await tester.pumpWidget(
        buildTestApp(bridge: bridge, native: zeroTexNative),
      );
      await tester.pumpAndSettle();
      expect(find.byType(Texture), findsNothing);

      final validTexNative = FakeMacNativeHostClient(previewTextureId: 42);
      await tester.pumpWidget(
        KeyedSubtree(
          key: const ValueKey<String>('valid-texture-scope'),
          child: buildTestApp(bridge: bridge, native: validTexNative),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(Texture), findsOneWidget);
    },
  );

  testWidgets(
    'shows Virtual Camera Inactive banner on Studio when extension is inactive',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1040, 1100));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final bridge = FakeBridgeControllerClient();
      final native = FakeMacNativeHostClient(
        initialStatus: const MacSystemIntegrationStatus(
          cameraExtensionStatus: 'needs_provisioning_profile',
          runningFromApplications: true,
        ),
      );

      await tester.pumpWidget(buildTestApp(bridge: bridge, native: native));
      await tester.pumpAndSettle();

      expect(find.text('Virtual camera is off'), findsOneWidget);
      await tester.tap(find.text('Set up camera'));
      await tester.pumpAndSettle();
      expect(find.text('Turn on LensBridge Camera'), findsOneWidget);
    },
  );

  testWidgets('renders cleanly without layout overflow at 2.0x text scaling', (
    WidgetTester tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(680, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final bridge = FakeBridgeControllerClient();
    final native = FakeMacNativeHostClient();

    await tester.pumpWidget(
      buildTestApp(bridge: bridge, native: native, textScale: 2.0),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
  });

  for (final mode in <ThemeMode>[ThemeMode.light, ThemeMode.dark]) {
    testWidgets(
      'meets WCAG contrast and tap-target guidelines in ${mode.name} theme',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1040, 1100));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final handle = tester.ensureSemantics();
        try {
          await tester.pumpWidget(
            buildTestApp(
              bridge: FakeBridgeControllerClient(),
              native: FakeMacNativeHostClient(),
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
