import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

import '../../state/android_camera_providers.dart';

/// Pure black screen for streaming from a mount:
/// - the local preview is detached, so the display and GPU draw no power
/// - the small status line moves between 8 spots every 30 s against burn-in
/// - only a deliberate long press wakes the screen, not a brush of the mount.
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

  /// Dim enough to be kind to an OLED panel, bright enough to read.
  static const Color _dimText = Color(0xFF8E959C);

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
    final live = telemetry.phase.isStreaming;
    final status = live
        ? '${telemetry.transport.label}  '
              '${telemetry.encodedFps.toStringAsFixed(0)} fps  '
              '${telemetry.batteryPercent}%'
        : 'Waiting for your Mac  ${telemetry.batteryPercent}%';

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
                  child: TallyIndicator(
                    state: live ? TallyState.live : TallyState.ready,
                    label: status,
                    textColor: _dimText,
                    style: LensBridgeTheme.tabularMetricStyle(
                      Theme.of(context).textTheme.labelMedium,
                    ),
                  ),
                ),
              ),
              Center(
                child: _HoldToWakeButton(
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

class _HoldToWakeButton extends StatelessWidget {
  const _HoldToWakeButton({required this.onUnlock});

  final VoidCallback onUnlock;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: 'Hold to wake screen',
      onLongPressHint: 'wake the screen',
      excludeSemantics: true,
      child: Material(
        color: const Color(0xFF000000),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(LensBridgeRadii.control),
          side: const BorderSide(color: Color(0xFF3A3F45)),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(LensBridgeRadii.control),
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
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  const Icon(
                    Icons.touch_app_outlined,
                    size: 18,
                    color: OledBlackoutScreen._dimText,
                  ),
                  const SizedBox(width: LensBridgeSpacing.sm),
                  Flexible(
                    child: Text(
                      'Hold to wake screen',
                      style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: OledBlackoutScreen._dimText,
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
