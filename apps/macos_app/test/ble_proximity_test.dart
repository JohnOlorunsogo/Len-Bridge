import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:macos_app/src/services/macos_native_channel.dart';
import 'package:macos_app/src/state/macos_studio_providers.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

  testWidgets('Mac starts BLE proximity and hands phone records to Rust', (
    tester,
  ) async {
    final bridge = FakeBridgeControllerClient();
    final native = FakeMacNativeHostClient();
    final container = ProviderContainer(
      overrides: [
        bridgeClientProvider.overrideWithValue(bridge),
        macNativeClientProvider.overrideWithValue(native),
        secureKeyVaultProvider.overrideWithValue(InMemoryKeyVault()),
        enableTelemetryTimerProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);

    container.read(macStudioProvider);
    await tester.pumpAndSettle();
    expect(container.read(macStudioProvider).initialized, isTrue);
    expect(native.bleProximityStarts, hasLength(1), reason: 'advertising');

    const record =
        '{"v":1,"fp":"a1b2c3d4","name":"Pixel","ctrl_port":0,'
        '"udp_port":0,"ips":[],"mounted":true}';
    native.emitBleProximityEndpoint(record);
    await tester.pump();
    expect(bridge.ingestedBleProximityPayloads.map(utf8.decode), [record]);
  });
}
