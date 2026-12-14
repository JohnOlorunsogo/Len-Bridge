import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

import '../../state/android_camera_providers.dart';

/// Pure `#000000` OLED Blackout Dock screen designed for lid-mounted Continuity
/// streaming:
/// - Detaches local `Camera2` preview surface so 0 GPU/display watts are wasted
/// - Pixel-shifts its compact status indicator across 8 positions every 30 s
/// - Guards against accidental mount/pocket touches via long-press unlock.
class OledBlackoutScreen extends ConsumerWidget {
  /// Creates an [OledBlackoutScreen].
  const OledBlackoutScreen({super.key});

  static const List<Alignment> _burnInSafeAlignments = <Alignment>[
    Alignment(-0.6, -0.55),
    Alignment(0.0, -0.55),
    Alignment(0.6, -0.55),
    Alignment(-0.55, 0.0),
    Alignment(0.55, 0.0),
    Alignment(-0.6, 0.45),
    Alignment(0.0, 0.45),
    Alignment(0.6, 0.45),
  ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final telemetry = ref.watch(
      androidCameraProvider.select((AndroidCompanionState s) => s.telemetry),
    );
    final shiftIdx = ref.watch(
      androidCameraProvider.select(
        (AndroidCompanionState s) => s.pixelShiftIndex,
      ),
    );
    final ctrl = ref.read(androidCameraProvider.notifier);
    final alignment =
        _burnInSafeAlignments[shiftIdx % _burnInSafeAlignments.length];

    return Scaffold(
      backgroundColor: const Color(0xFF000000),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(LensBridgeSpacing.xl),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Expanded(
                child: AnimatedAlign(
                  duration: const Duration(milliseconds: 600),
                  alignment: alignment,
                  child: _PixelShiftedStatusPill(
                    transportLabel: telemetry.transport.label,
                    fps: telemetry.encodedFps,
                    batteryPercent: telemetry.batteryPercent,
                    thermalState: telemetry.thermalState,
                  ),
                ),
              ),
              Center(
                child: _LongPressUnlockButton(
                  onUnlock: () {
                    unawaited(ctrl.setOledBlackout(enabled: false));
                    context.go('/');
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PixelShiftedStatusPill extends StatelessWidget {
  const _PixelShiftedStatusPill({
    required this.transportLabel,
    required this.fps,
    required this.batteryPercent,
    required this.thermalState,
  });

  final String transportLabel;
  final double fps;
  final int batteryPercent;
  final String thermalState;

  @override
  Widget build(BuildContext context) {
    final summary =
        'OLED Blackout · $transportLabel · ${fps.toStringAsFixed(0)} FPS · '
        '$batteryPercent% ($thermalState)';

    return DecoratedBox(
      decoration: BoxDecoration(
        color: const Color(0xFF090D16),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: const Color(0xFF334155)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: LensBridgeSpacing.lg,
          vertical: LensBridgeSpacing.sm,
        ),
        child: Text(
          summary,
          textAlign: TextAlign.center,
          style: LensBridgeTheme.tabularMetricStyle(
            Theme.of(context).textTheme.bodySmall,
          ).copyWith(color: const Color(0xFFCBD5E1)),
        ),
      ),
    );
  }
}

class _LongPressUnlockButton extends StatelessWidget {
  const _LongPressUnlockButton({required this.onUnlock});

  final VoidCallback onUnlock;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: 'Long press to exit OLED Blackout Dock',
      excludeSemantics: true,
      child: Material(
        color: const Color(0xFF0F172A),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: const BorderSide(color: Color(0xFF64748B)),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onLongPress: onUnlock,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 220, minHeight: 52),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: LensBridgeSpacing.lg,
                vertical: LensBridgeSpacing.md,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  const Icon(
                    Icons.lock_open_rounded,
                    size: 18,
                    color: Color(0xFFE2E8F0),
                  ),
                  const SizedBox(width: LensBridgeSpacing.sm),
                  Flexible(
                    child: Text(
                      'Long-Press to Exit OLED Dock',
                      style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: const Color(0xFFE2E8F0),
                        fontWeight: FontWeight.w600,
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
