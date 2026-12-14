import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../state/android_camera_providers.dart';

/// Controls whether the live hardware [MobileScanner] camera widget is mounted
/// (`false` during headless `testWidgets`).
final Provider<bool> enableLiveQrCameraProvider = Provider<bool>(
  (Ref ref) => true,
);

/// `Noise_XXpsk3` QR Pairing screen scanning `lensbridge://pair?d=...` codes
/// displayed on macOS Studio, with manual URI entry fallback.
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

    return Scaffold(
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(LensBridgeSpacing.lg),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: LensBridgeSpacing.sm,
                runSpacing: LensBridgeSpacing.sm,
                children: <Widget>[
                  Text(
                    'Pair with Mac Studio',
                    style: theme.textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  _PairNavButton(
                    icon: Icons.arrow_back_rounded,
                    label: 'Back',
                    onTap: () => context.go('/'),
                  ),
                ],
              ),
              const SizedBox(height: LensBridgeSpacing.lg),
              HairlineSectionCard(
                title: 'Scan Mac LensBridge QR Code',
                child: SizedBox(
                  height: 220,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(12),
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
                        : const DecoratedBox(
                            decoration: BoxDecoration(color: Color(0xFF0F172A)),
                            child: Center(
                              child: Text(
                                'Camera QR Scanner Standby',
                                style: TextStyle(
                                  color: Color(0xFFF8FAFC),
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                  ),
                ),
              ),
              const SizedBox(height: LensBridgeSpacing.lg),
              HairlineSectionCard(
                title: 'Or Paste Pairing URI',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    TextField(
                      controller: _uriController,
                      decoration: const InputDecoration(
                        labelText: 'Mac Pairing URI',
                        hintText: 'lensbridge://pair?d=...',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: LensBridgeSpacing.md),
                    _PairNavButton(
                      icon: Icons.verified_outlined,
                      label: busy ? 'Pairing…' : 'Verify & Pair Mac',
                      primary: true,
                      onTap: () => unawaited(_submitUri(_uriController.text)),
                    ),
                    if (message != null && message.isNotEmpty) ...<Widget>[
                      const SizedBox(height: LensBridgeSpacing.md),
                      Text(
                        message,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PairNavButton extends StatelessWidget {
  const _PairNavButton({
    required this.icon,
    required this.label,
    required this.onTap,
    this.primary = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bg = primary ? scheme.primary : Colors.transparent;
    final fg = primary ? scheme.onPrimary : scheme.onSurface;

    return Semantics(
      button: true,
      label: label,
      excludeSemantics: true,
      child: Material(
        color: bg,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: primary ? scheme.primary : scheme.outline),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 56, minHeight: 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: LensBridgeSpacing.lg,
                vertical: LensBridgeSpacing.sm,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  Icon(icon, size: 18, color: fg),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      label,
                      style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: fg,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
