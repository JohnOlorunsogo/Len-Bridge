import 'package:flutter/material.dart';

import '../theme/lensbridge_theme.dart';

/// One option in a [SegmentedChoice].
@immutable
class ChoiceSegment<T> {
  /// Creates a [ChoiceSegment].
  const ChoiceSegment({
    required this.value,
    required this.label,
    this.icon,
    this.semanticLabel,
    this.tabular = false,
  });

  /// Value reported when this segment is picked.
  final T value;

  /// Visible text.
  final String label;

  /// Optional leading icon.
  final IconData? icon;

  /// Screen-reader text; defaults to [label].
  final String? semanticLabel;

  /// Sets [label] in tabular figures (lens ratios, angles).
  final bool tabular;
}

/// A recessed track of options with the picked one raised in focus-mark
/// yellow, like the index on a lens ring. Wraps onto more rows when narrow.
class SegmentedChoice<T> extends StatelessWidget {
  /// Creates a [SegmentedChoice].
  const SegmentedChoice({
    required this.segments,
    required this.selected,
    required this.onSelected,
    this.expand = false,
    super.key,
  });

  /// Options, in order.
  final List<ChoiceSegment<T>> segments;

  /// The picked value, or `null` for none.
  final T? selected;

  /// Called with the tapped segment's value.
  final ValueChanged<T> onSelected;

  /// Stretches segments to share the full width equally.
  final bool expand;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final perSegment = constraints.maxWidth / segments.length;
        final showIcons = !expand || perSegment >= 128;
        return _track(scheme, <Widget>[
          for (final segment in segments)
            _Segment<T>(
              segment: segment,
              showIcon: showIcons,
              selected: segment.value == selected,
              onTap: () => onSelected(segment.value),
            ),
        ]);
      },
    );
  }

  Widget _track(ColorScheme scheme, List<Widget> children) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(LensBridgeRadii.control),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(3),
        child: expand
            ? Row(
                children: <Widget>[
                  for (final child in children) Expanded(child: child),
                ],
              )
            : Wrap(spacing: 2, runSpacing: 2, children: children),
      ),
    );
  }
}

class _Segment<T> extends StatelessWidget {
  const _Segment({
    required this.segment,
    required this.showIcon,
    required this.selected,
    required this.onTap,
  });

  final ChoiceSegment<T> segment;
  final bool showIcon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = LensBridgeTokens.of(context);
    final fg = selected ? tokens.onFocusMark : theme.colorScheme.onSurface;
    final base = theme.textTheme.labelLarge?.copyWith(color: fg);

    return Semantics(
      button: true,
      selected: selected,
      inMutuallyExclusiveGroup: true,
      label: segment.semanticLabel ?? segment.label,
      excludeSemantics: true,
      child: Material(
        color: selected ? tokens.focusMark : Colors.transparent,
        borderRadius: BorderRadius.circular(LensBridgeRadii.segment),
        child: InkWell(
          borderRadius: BorderRadius.circular(LensBridgeRadii.segment),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 48, minHeight: 44),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: LensBridgeSpacing.md,
                vertical: LensBridgeSpacing.sm,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  if (showIcon && segment.icon != null) ...<Widget>[
                    Icon(segment.icon, size: 18, color: fg),
                    const SizedBox(width: 6),
                  ],
                  Flexible(
                    child: Text(
                      segment.label,
                      textAlign: TextAlign.center,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.fade,
                      style: segment.tabular
                          ? LensBridgeTheme.tabularMetricStyle(base)
                          : base,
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
