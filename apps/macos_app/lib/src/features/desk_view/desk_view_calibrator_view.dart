import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

import '../../state/macos_studio_providers.dart';

/// Turns Desk View on and matches its correction to the laptop lid's angle.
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
    final tilt = effects.deskViewTiltDeg;
    double? selected;
    for (final deg in _tiltPresets) {
      if ((tilt - deg).abs() < 1.5) {
        selected = deg;
      }
    }

    return SingleChildScrollView(
      padding: const EdgeInsets.all(LensBridgeSpacing.xl),
      child: Align(
        alignment: Alignment.topLeft,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Semantics(
                header: true,
                child: Text('Desk View', style: theme.textTheme.headlineMedium),
              ),
              const SizedBox(height: LensBridgeSpacing.sm),
              Text(
                "Shows what's on your desk from above, using the phone's "
                'ultra-wide lens. Good for sketches, documents and hands-on '
                'demos.',
                style: theme.textTheme.bodyLarge,
              ),
              const SizedBox(height: LensBridgeSpacing.xl),
              HairlineSectionCard(
                child: ContinuityEffectTile(
                  icon: Icons.table_restaurant_rounded,
                  title: 'Desk View',
                  subtitle:
                      'Switches to the 0.5x lens and straightens the desk',
                  enabled: effects.deskView,
                  onChanged: (bool v) => unawaited(
                    ctrl.updateEffects(effects.copyWith(deskView: v)),
                  ),
                ),
              ),
              const SizedBox(height: LensBridgeSpacing.lg),
              HairlineSectionCard(
                title: 'Lid angle',
                description:
                    'Pick the angle between your laptop lid and the desk. '
                    'Paper looks square when it matches.',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      '${tilt.toStringAsFixed(0)}° from vertical',
                      style: LensBridgeTheme.tabularMetricStyle(
                        theme.textTheme.headlineSmall,
                      ),
                    ),
                    const SizedBox(height: LensBridgeSpacing.md),
                    SegmentedChoice<double>(
                      selected: selected,
                      onSelected: (double deg) => unawaited(
                        ctrl.updateEffects(
                          effects.copyWith(
                            deskView: true,
                            deskViewTiltDeg: deg,
                          ),
                        ),
                      ),
                      segments: <ChoiceSegment<double>>[
                        for (final deg in _tiltPresets)
                          ChoiceSegment<double>(
                            value: deg,
                            label: '${deg.toStringAsFixed(0)}°',
                            semanticLabel:
                                'Lid angle ${deg.toStringAsFixed(0)} degrees',
                            tabular: true,
                          ),
                      ],
                    ),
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
