import 'package:flutter/material.dart';

import '../theme/lensbridge_theme.dart';

/// Minimalist Material 3 container with a 1px hairline border and optional header.
class HairlineSectionCard extends StatelessWidget {
  /// Creates a [HairlineSectionCard].
  const HairlineSectionCard({
    required this.child,
    this.title,
    this.trailing,
    this.padding = const EdgeInsets.all(LensBridgeSpacing.lg),
    super.key,
  });

  /// Optional section heading displayed above [child].
  final String? title;

  /// Optional trailing status badge or action widget next to [title].
  final Widget? trailing;

  /// Interior padding on the 8-point grid.
  final EdgeInsetsGeometry padding;

  /// Card body content.
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: padding,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (title != null) ...<Widget>[
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: LensBridgeSpacing.sm,
                runSpacing: LensBridgeSpacing.xs,
                children: <Widget>[
                  Text(
                    title!,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: theme.colorScheme.onSurface,
                    ),
                  ),
                  if (trailing != null) trailing!,
                ],
              ),
              const SizedBox(height: LensBridgeSpacing.md),
            ],
            child,
          ],
        ),
      ),
    );
  }
}
