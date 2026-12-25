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

/// A tally light with a text label. The label always says the state in
/// words, so colour is never the only signal.
class TallyIndicator extends StatefulWidget {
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
  State<TallyIndicator> createState() => _TallyIndicatorState();
}

class _TallyIndicatorState extends State<TallyIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _breath = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1600),
    lowerBound: 0.55,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAnimation();
  }

  @override
  void didUpdateWidget(TallyIndicator oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncAnimation();
  }

  void _syncAnimation() {
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (widget.state == TallyState.live && !reduceMotion) {
      if (!_breath.isAnimating) {
        _breath.repeat(reverse: true);
      }
    } else {
      _breath
        ..stop()
        ..value = 1;
    }
  }

  @override
  void dispose() {
    _breath.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = LensBridgeTokens.of(context);
    final color = switch (widget.state) {
      TallyState.live => tokens.tally,
      TallyState.ready => tokens.healthy,
      TallyState.offline => theme.colorScheme.outline,
    };
    final dot = switch (widget.state) {
      TallyState.offline => BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: color, width: 2),
      ),
      _ => BoxDecoration(shape: BoxShape.circle, color: color),
    };

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        FadeTransition(
          opacity: _breath,
          child: Container(width: 10, height: 10, decoration: dot),
        ),
        const SizedBox(width: LensBridgeSpacing.sm),
        Flexible(
          child: Text(
            widget.label,
            overflow: TextOverflow.ellipsis,
            style: (widget.style ?? theme.textTheme.labelLarge)?.copyWith(
              color: widget.textColor ?? theme.colorScheme.onSurface,
            ),
          ),
        ),
      ],
    );
  }
}
