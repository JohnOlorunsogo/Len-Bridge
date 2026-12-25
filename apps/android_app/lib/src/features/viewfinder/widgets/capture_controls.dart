import 'package:flutter/material.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

import '../../../state/capture_orientation.dart';

/// Lens, orientation, torch and screen controls for the phone.
class CaptureControls extends StatelessWidget {
  /// Creates [CaptureControls].
  const CaptureControls({
    required this.lenses,
    required this.telemetry,
    required this.orientation,
    required this.onSelectLens,
    required this.onSelectLock,
    required this.onRotate,
    required this.onToggleTorch,
    required this.onBlackout,
    super.key,
  });

  /// Lenses this phone has.
  final List<CameraLensInfo> lenses;

  /// Live stream telemetry.
  final TelemetrySnapshot telemetry;

  /// Current orientation choice.
  final CaptureOrientation orientation;

  /// Switches lens.
  final ValueChanged<CameraLensInfo> onSelectLens;

  /// Changes the orientation lock.
  final ValueChanged<CaptureOrientationLock> onSelectLock;

  /// Rotates the picture 90° clockwise.
  final VoidCallback onRotate;

  /// Turns the torch on or off.
  final VoidCallback onToggleTorch;

  /// Blacks out the screen while docked.
  final VoidCallback onBlackout;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        HairlineSectionCard(
          title: 'Lens',
          child: OpticalLensSelector(
            lenses: lenses,
            activeZoomRatio: telemetry.activeZoomRatio,
            activeLensId: telemetry.activeLensId,
            onSelectLens: onSelectLens,
            expand: lenses.length <= 4,
          ),
        ),
        const SizedBox(height: LensBridgeSpacing.md),
        _OrientationPanel(
          orientation: orientation,
          onSelectLock: onSelectLock,
          onRotate: onRotate,
        ),
        const SizedBox(height: LensBridgeSpacing.md),
        Row(
          children: <Widget>[
            Expanded(
              child: _TorchButton(
                on: telemetry.torchEnabled,
                onPressed: onToggleTorch,
              ),
            ),
            const SizedBox(width: LensBridgeSpacing.sm),
            Expanded(
              child: FilledButton.icon(
                onPressed: onBlackout,
                icon: const Icon(Icons.nightlight_round, size: 18),
                label: const Text('Black out screen'),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _OrientationPanel extends StatelessWidget {
  const _OrientationPanel({
    required this.orientation,
    required this.onSelectLock,
    required this.onRotate,
  });

  final CaptureOrientation orientation;
  final ValueChanged<CaptureOrientationLock> onSelectLock;
  final VoidCallback onRotate;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final description = switch (orientation.lock) {
      CaptureOrientationLock.auto => 'Follows how the phone is held.',
      CaptureOrientationLock.landscape => 'Always sends a wide picture.',
      CaptureOrientationLock.portrait => 'Always sends a tall picture.',
    };

    return HairlineSectionCard(
      title: 'Orientation',
      description: description,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          SegmentedChoice<CaptureOrientationLock>(
            expand: true,
            selected: orientation.lock,
            onSelected: onSelectLock,
            segments: const <ChoiceSegment<CaptureOrientationLock>>[
              ChoiceSegment<CaptureOrientationLock>(
                value: CaptureOrientationLock.auto,
                label: 'Auto',
                icon: Icons.screen_rotation_rounded,
                semanticLabel: 'Automatic orientation',
              ),
              ChoiceSegment<CaptureOrientationLock>(
                value: CaptureOrientationLock.landscape,
                label: 'Landscape',
                icon: Icons.crop_landscape_rounded,
              ),
              ChoiceSegment<CaptureOrientationLock>(
                value: CaptureOrientationLock.portrait,
                label: 'Portrait',
                icon: Icons.crop_portrait_rounded,
              ),
            ],
          ),
          const SizedBox(height: LensBridgeSpacing.md),
          Wrap(
            spacing: LensBridgeSpacing.md,
            runSpacing: LensBridgeSpacing.sm,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              OutlinedButton.icon(
                onPressed: onRotate,
                icon: const Icon(Icons.rotate_90_degrees_cw_outlined, size: 18),
                label: const Text('Rotate 90°'),
              ),
              Text(
                orientation.degrees == 0
                    ? 'Not rotated'
                    : 'Rotated ${orientation.degrees}° clockwise',
                style: LensBridgeTheme.tabularMetricStyle(
                  theme.textTheme.bodyMedium,
                ).copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _TorchButton extends StatelessWidget {
  const _TorchButton({required this.on, required this.onPressed});

  final bool on;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final tokens = LensBridgeTokens.of(context);
    final icon = Icon(
      on ? Icons.flashlight_on_rounded : Icons.flashlight_off_rounded,
      size: 18,
    );
    return Semantics(
      toggled: on,
      child: on
          ? FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: tokens.focusMark,
                foregroundColor: tokens.onFocusMark,
              ),
              onPressed: onPressed,
              icon: icon,
              label: const Text('Torch on'),
            )
          : OutlinedButton.icon(
              onPressed: onPressed,
              icon: icon,
              label: const Text('Torch'),
            ),
    );
  }
}
