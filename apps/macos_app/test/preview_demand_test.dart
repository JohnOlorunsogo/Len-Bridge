import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:macos_app/src/features/studio_controls/studio_controls_view.dart';
import 'package:macos_app/src/macos_studio_app.dart';
import 'package:macos_app/src/services/macos_native_channel.dart';
import 'package:macos_app/src/state/macos_studio_providers.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

  testWidgets(
      'phone preview demand follows the Studio tab and window visibility',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1040, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final bridge = FakeBridgeControllerClient();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          bridgeClientProvider.overrideWithValue(bridge),
          macNativeClientProvider.overrideWithValue(FakeMacNativeHostClient()),
          secureKeyVaultProvider.overrideWithValue(InMemoryKeyVault()),
          enableTelemetryTimerProvider.overrideWithValue(false),
        ],
        child: const LensBridgeMacStudioApp(themeMode: ThemeMode.dark),
      ),
    );
    await tester.pumpAndSettle();
    expect(bridge.previewOpenCalls.last, isTrue, reason: 'Studio visible');

    GoRouter.of(tester.element(find.byType(StudioControlsView))).go('/pairing');
    await tester.pumpAndSettle();
    expect(bridge.previewOpenCalls.last, isFalse, reason: 'left Studio tab');

    final router = GoRouter.of(tester.element(find.byType(Scaffold).first));
    router.go('/');
    await tester.pumpAndSettle();
    expect(bridge.previewOpenCalls.last, isTrue);

    // Hidden to the Menu Bar / Cmd-H: the phone may drop to armed standby.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();
    expect(bridge.previewOpenCalls.last, isFalse, reason: 'window hidden');

    // Shown again but not yet frontmost: the preview is visible, so stream.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(bridge.previewOpenCalls.last, isTrue, reason: 'window back');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(bridge.previewOpenCalls.last, isTrue);
  });
}
