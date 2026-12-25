import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../state/android_camera_providers.dart';
import '../../widgets/screen_header.dart';

/// Controls whether the live hardware [MobileScanner] camera widget is mounted
/// (`false` during headless `testWidgets`).
final Provider<bool> enableLiveQrCameraProvider = Provider<bool>(
  (Ref ref) => true,
);

/// Scans the pairing QR code shown by LensBridge on the Mac, with a pasted
/// link as the fallback.
class QrPairScreen extends ConsumerStatefulWidget {
  /// Creates a [QrPairScreen].
  const QrPairScreen({super.key});

  @override
  ConsumerState<QrPairScreen> createState() => _QrPairScreenState();
}

class _QrPairScreenState extends ConsumerState<QrPairScreen> {
  final TextEditingController _uriController = TextEditingController();
  MobileScannerController? _scannerController;
  bool _handledScan = false;

  @override
  void dispose() {
    unawaited(_scannerController?.dispose());
    _uriController.dispose();
    super.dispose();
  }

  Future<void> _submitUri(String uri) async {
    if (_handledScan) {
      return;
    }
    _handledScan = true;
    // Release the QR scanner's CameraX/Camera2 handle BEFORE Noise pairing
    // completes so incoming StartStream from macOS does not hit CAMERA_IN_USE.
    try {
      await _scannerController?.stop();
    } on Exception {
      // Ignore if scanner was already stopped or unmounted.
    }
    final ok = await ref
        .read(androidCameraProvider.notifier)
        .pairFromQrUri(uri);
    if (!mounted) {
      return;
    }
    if (ok) {
      context.go('/');
    } else {
      _handledScan = false;
      try {
        await _scannerController?.start();
      } on Exception {
        // Ignore restart failure on test or headless environments.
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final liveScanner = ref.watch(enableLiveQrCameraProvider);
    if (liveScanner && _scannerController == null) {
      _scannerController = MobileScannerController();
    }
    final busy = ref.watch(
      androidCameraProvider.select((AndroidCompanionState s) => s.pairingBusy),
    );
    final message = ref.watch(
      androidCameraProvider.select(
        (AndroidCompanionState s) => s.statusMessage,
      ),
    );
    final theme = Theme.of(context);
    final tokens = LensBridgeTokens.of(context);

    return Scaffold(
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: ListView(
              padding: const EdgeInsets.all(LensBridgeSpacing.lg),
              children: <Widget>[
                ScreenHeader(
                  title: 'Pair with your Mac',
                  onBack: () => context.go('/'),
                ),
                const SizedBox(height: LensBridgeSpacing.md),
                Text(
                  'On your Mac, open LensBridge and choose Pair phone. '
                  'Then point this camera at the code.',
                  style: theme.textTheme.bodyLarge,
                ),
                const SizedBox(height: LensBridgeSpacing.lg),
                ViewfinderFrame(
                  aspectRatio: 1,
                  child: liveScanner
                      ? MobileScanner(
                          controller: _scannerController,
                          onDetect: (BarcodeCapture capture) {
                            for (final code in capture.barcodes) {
                              final raw = code.rawValue;
                              if (raw != null &&
                                  raw.startsWith('lensbridge://pair')) {
                                unawaited(_submitUri(raw));
                                break;
                              }
                            }
                          },
                        )
                      : Center(
                          child: Text(
                            'Scanner paused',
                            style: theme.textTheme.titleMedium?.copyWith(
                              color: tokens.osdText,
                            ),
                          ),
                        ),
                ),
                if (message != null && message.isNotEmpty) ...<Widget>[
                  const SizedBox(height: LensBridgeSpacing.md),
                  StatusNotice(
                    message: message,
                    tone: ref.read(androidCameraProvider).statusIsProblem
                        ? StatusTone.warning
                        : StatusTone.info,
                  ),
                ],
                const SizedBox(height: LensBridgeSpacing.lg),
                HairlineSectionCard(
                  title: "Can't scan?",
                  description:
                      'Copy the pairing link on your Mac and paste it here.',
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      TextField(
                        controller: _uriController,
                        keyboardType: TextInputType.url,
                        decoration: const InputDecoration(
                          labelText: 'Pairing link',
                          hintText: 'lensbridge://pair?d=…',
                        ),
                        onSubmitted: (String v) => unawaited(_submitUri(v)),
                      ),
                      const SizedBox(height: LensBridgeSpacing.md),
                      FilledButton(
                        onPressed: busy
                            ? null
                            : () => unawaited(_submitUri(_uriController.text)),
                        child: Text(busy ? 'Pairing…' : 'Pair'),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
