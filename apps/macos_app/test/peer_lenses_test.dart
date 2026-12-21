import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:macos_app/src/macos_studio_app.dart';
import 'package:macos_app/src/services/macos_native_channel.dart';
import 'package:macos_app/src/state/macos_studio_providers.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

  testWidgets("Mac lens buttons open the phone's reported camera IDs",
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1040, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final bridge = FakeBridgeControllerClient();
    final container = ProviderContainer(
      overrides: [
        bridgeClientProvider.overrideWithValue(bridge),
        macNativeClientProvider.overrideWithValue(FakeMacNativeHostClient()),
        secureKeyVaultProvider.overrideWithValue(InMemoryKeyVault()),
        enableTelemetryTimerProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const LensBridgeMacStudioApp(themeMode: ThemeMode.dark),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('3x'), findsOneWidget, reason: 'presets before a report');

    // A Redmi reports a standalone ultra-wide camera "2" and no telephoto.
    bridge.peerLenses = const <CameraLensInfo>[
      CameraLensInfo(lensId: '2', label: '0.6x', zoomRatio: 1.0, isUltraWide: true),
      CameraLensInfo(lensId: '0', label: '1x', zoomRatio: 1.0),
    ];
    container.read(macStudioProvider.notifier).refreshTelemetry();
    await tester.pumpAndSettle();

    expect(find.text('3x'), findsNothing);
    await tester.ensureVisible(find.text('0.6x'));
    await tester.tap(find.text('0.6x'));
    await tester.pumpAndSettle();
    expect(bridge.readTelemetry().activeLensId, '2');
  });
}
