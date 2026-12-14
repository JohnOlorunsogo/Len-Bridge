import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

import '../../state/macos_studio_providers.dart';

/// Interactive calibrator for Continuity Desk View (`0.5x` Ultra-Wide +
/// `CIPerspectiveCorrection` homography warp on Apple Silicon Metal).
class DeskViewCalibratorView extends ConsumerWidget {
  /// Creates a [DeskViewCalibratorView].
  const DeskViewCalibratorView({super.key});

  static const List<double> _tiltPresets = <double>[18, 24, 28, 34, 40];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final effects = ref.watch(
      macStudioProvider.select((MacStudioState s) => s.effects),
    );
    final ctrl = ref.read(macStudioProvider.notifier);
    final theme = Theme.of(context);

    return SingleChildScrollView(
      padding: const EdgeInsets.all(LensBridgeSpacing.xl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          HairlineSectionCard(
            title: 'Continuity Desk View (0.5x Ultra-Wide Homography)',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                ContinuityEffectTile(
                  icon: Icons.table_restaurant_rounded,
                  title: 'Enable Desk View Overhead Warp',
                  subtitle:
                      'Automatically engages 0.5x Ultra-Wide lens and rectifies '
                      'your physical desk into a flat overhead workspace',
                  enabled: effects.deskView,
                  onChanged: (bool v) => unawaited(
                    ctrl.updateEffects(effects.copyWith(deskView: v)),
                  ),
                ),
                const SizedBox(height: LensBridgeSpacing.lg),
                Text(
                  'Lid Mount Tilt Angle · '
                  '${effects.deskViewTiltDeg.toStringAsFixed(0)}°',
                  style: LensBridgeTheme.tabularMetricStyle(
                    theme.textTheme.titleSmall,
                  ).copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: LensBridgeSpacing.sm),
                Text(
                  'Match the angle between your MacBook display lid and desk '
                  'surface so documents, sketches, and keyboards look square.',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: LensBridgeSpacing.md),
                Wrap(
                  spacing: LensBridgeSpacing.sm,
                  runSpacing: LensBridgeSpacing.sm,
                  children: <Widget>[
                    for (final deg in _tiltPresets)
                      _TiltPresetButton(
                        degrees: deg,
                        selected: (effects.deskViewTiltDeg - deg).abs() < 1.5,
                        onTap: () => unawaited(
                          ctrl.updateEffects(
                            effects.copyWith(
                              deskView: true,
                              deskViewTiltDeg: deg,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _TiltPresetButton extends StatelessWidget {
  const _TiltPresetButton({
    required this.degrees,
    required this.selected,
    required this.onTap,
  });

  final double degrees;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bg = selected ? scheme.primary : Colors.transparent;
    final fg = selected ? scheme.onPrimary : scheme.onSurface;
    final label = '${degrees.toStringAsFixed(0)}°';

    return Semantics(
      button: true,
      selected: selected,
      label: 'Set Desk View tilt angle to $label',
      excludeSemantics: true,
      child: Material(
        color: bg,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: selected ? scheme.primary : scheme.outline),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 64, minHeight: 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: LensBridgeSpacing.md,
                vertical: LensBridgeSpacing.sm,
              ),
              child: Center(
                widthFactor: 1,
                child: Text(
                  label,
                  style: LensBridgeTheme.tabularMetricStyle(
                    Theme.of(context).textTheme.labelLarge,
                  ).copyWith(color: fg, fontWeight: FontWeight.w700),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
