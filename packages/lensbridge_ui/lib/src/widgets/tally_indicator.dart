import 'package:flutter/material.dart';

import '../theme/lensbridge_theme.dart';

/// Connection states a tally light can show.
enum TallyState {
  /// Streaming to the Mac: solid red, breathing gently.
  live,

  /// Connected and waiting for an app to open the camera: green.
  ready,

  /// Not connected: hollow ring.
  offline,
}

/// A tally light with a text label. Steady, like the lamp on a studio
/// camera; the label always says the state in words, so colour is never the
/// only signal.
class TallyIndicator extends StatelessWidget {
  /// Creates a [TallyIndicator].
  const TallyIndicator({
    required this.state,
    required this.label,
    this.textColor,
    this.style,
    super.key,
  });

  /// Which light to show.
  final TallyState state;

  /// Words beside the light, e.g. "Live on MacBook Pro".
  final String label;

  /// Label colour; defaults to the theme's `onSurface`.
  final Color? textColor;

  /// Label style; defaults to `labelLarge`.
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = LensBridgeTokens.of(context);
    final color = switch (state) {
      TallyState.live => tokens.tally,
      TallyState.ready => tokens.healthy,
      TallyState.offline => theme.colorScheme.outline,
    };
    final dot = switch (state) {
      TallyState.offline => BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: color, width: 2),
      ),
      TallyState.live => BoxDecoration(
        shape: BoxShape.circle,
        color: color,
        boxShadow: <BoxShadow>[
          BoxShadow(color: color.withValues(alpha: 0.55), blurRadius: 6),
        ],
      ),
      TallyState.ready => BoxDecoration(shape: BoxShape.circle, color: color),
    };

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Container(width: 10, height: 10, decoration: dot),
        const SizedBox(width: LensBridgeSpacing.sm),
        Flexible(
          child: Text(
            label,
            overflow: TextOverflow.ellipsis,
            style: (style ?? theme.textTheme.labelLarge)?.copyWith(
              color: textColor ?? theme.colorScheme.onSurface,
            ),
          ),
        ),
      ],
    );
  }
}
