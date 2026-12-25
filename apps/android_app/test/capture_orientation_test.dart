import 'package:android_app/src/services/android_native_channel.dart';
import 'package:android_app/src/state/android_camera_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';

void main() {
  test('round-trips through storage and wraps quarter turns', () {
    const o = CaptureOrientation(
      lock: CaptureOrientationLock.landscape,
      quarterTurns: 3,
    );
    expect(CaptureOrientation.decode(o.encode()), o);
    expect(o.rotatedClockwise().quarterTurns, 0);
    expect(o.rotatedClockwise().lock, CaptureOrientationLock.landscape);
    expect(CaptureOrientation.decode(null), const CaptureOrientation());
    expect(CaptureOrientation.decode('garbage'), const CaptureOrientation());
  });

  test(
    'sends lock and rotation to the camera and restores them on start',
    () async {
      final vault = InMemoryAndroidSecureVault();
      ProviderContainer start(FakeAndroidNativeClient native) =>
          ProviderContainer(
            overrides: [
              androidBridgeClientProvider.overrideWithValue(
                FakeBridgeControllerClient(),
              ),
              androidNativeClientProvider.overrideWithValue(native),
              androidSecureVaultProvider.overrideWithValue(vault),
              enableAndroidTimersProvider.overrideWithValue(false),
            ],
          );
      Future<void> settle(ProviderContainer c) async {
        c.read(androidCameraProvider);
        while (!c.read(androidCameraProvider).initialized) {
          await Future<void>.delayed(Duration.zero);
        }
      }

      final first = FakeAndroidNativeClient();
      final c1 = start(first);
      await settle(c1);
      final ctrl = c1.read(androidCameraProvider.notifier);
      await ctrl.setOrientationLock(CaptureOrientationLock.landscape);
      await ctrl.rotateCaptureClockwise();
      expect(first.captureOrientations.last.encode(), 'landscape:1');
      expect(
        c1.read(androidCameraProvider).captureOrientation.lock,
        CaptureOrientationLock.landscape,
      );
      c1.dispose();

      final second = FakeAndroidNativeClient();
      final c2 = start(second);
      await settle(c2);
      expect(second.captureOrientations.single.encode(), 'landscape:1');
      expect(c2.read(androidCameraProvider).captureOrientation.degrees, 90);
      c2.dispose();
    },
  );
}
