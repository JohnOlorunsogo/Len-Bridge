import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:macos_app/src/macos_studio_app.dart';
import 'package:macos_app/src/services/macos_native_channel.dart';
import 'package:macos_app/src/state/macos_studio_providers.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _trustedKey = 'lensbridge_mac_trusted_phones_v1';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

  Future<ProviderContainer> boot(
    WidgetTester tester,
    FakeBridgeControllerClient bridge,
    InMemoryKeyVault vault,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1040, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final container = ProviderContainer(
      overrides: [
        bridgeClientProvider.overrideWithValue(bridge),
        macNativeClientProvider.overrideWithValue(FakeMacNativeHostClient()),
        secureKeyVaultProvider.overrideWithValue(vault),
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
    return container;
  }

  testWidgets('fresh install trusts no phone until QR pairing adds one',
      (tester) async {
    final bridge = FakeBridgeControllerClient();
    final vault = InMemoryKeyVault();
    final container = await boot(tester, bridge, vault);

    expect(bridge.getTrustedPeerKeys(), isEmpty);
    expect(await vault.readSecret(_trustedKey), '[]');

    // Rust pins the phone during QR pairing; the next telemetry tick saves it.
    bridge.setTrustedPeerKeys(<String>['phoneKeyA']);
    container.read(macStudioProvider.notifier).refreshTelemetry();
    await tester.pumpAndSettle();
    expect(await vault.readSecret(_trustedKey), '["phoneKeyA"]');
  });

  testWidgets('relaunch restores the saved phone list', (tester) async {
    final bridge = FakeBridgeControllerClient();
    final vault = InMemoryKeyVault();
    await vault.writeSecret('lensbridge_mac_x25519_priv_v1', 'priv');
    await vault.writeSecret('lensbridge_mac_x25519_pub_v1', 'pub');
    await vault.writeSecret(_trustedKey, '["phoneKeyA","phoneKeyB"]');
    await boot(tester, bridge, vault);
    expect(bridge.getTrustedPeerKeys(), <String>['phoneKeyA', 'phoneKeyB']);
  });

  testWidgets('upgrade from a build without pinning leaves the list unset',
      (tester) async {
    final bridge = FakeBridgeControllerClient();
    final vault = InMemoryKeyVault();
    await vault.writeSecret('lensbridge_mac_x25519_priv_v1', 'priv');
    await vault.writeSecret('lensbridge_mac_x25519_pub_v1', 'pub');
    await boot(tester, bridge, vault);
    // Rust then pins the first phone that reconnects with IK.
    expect(bridge.getTrustedPeerKeys(), isNull);
    expect(await vault.readSecret(_trustedKey), isNull);
  });
}
