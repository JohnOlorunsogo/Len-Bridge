import 'package:flutter/material.dart';

import '../theme/lensbridge_theme.dart';

/// A raised panel grouping related controls, with an optional heading and a
/// trailing action beside it.
class HairlineSectionCard extends StatelessWidget {
  /// Creates a [HairlineSectionCard].
  const HairlineSectionCard({
    required this.child,
    this.title,
    this.description,
    this.trailing,
    this.padding = const EdgeInsets.all(LensBridgeSpacing.lg),
    super.key,
  });

  /// Heading above [child].
  final String? title;

  /// One sentence under the heading explaining the panel.
  final String? description;

  /// Action or status shown beside [title].
  final Widget? trailing;

  /// Interior padding.
  final EdgeInsetsGeometry padding;

  /// Panel content.
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hasHeader = title != null || trailing != null;

    return Card(
      child: Padding(
        padding: padding,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (hasHeader) ...<Widget>[
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: LensBridgeSpacing.sm,
                runSpacing: LensBridgeSpacing.sm,
                children: <Widget>[
                  if (title != null)
                    Semantics(
                      header: true,
                      child: Text(
                        title!,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontFamily: LensBridgeTheme.displayFamily,
                          fontSize: 14.5,
                        ),
                      ),
                    ),
                  if (trailing != null) trailing!,
                ],
              ),
              if (description != null) ...<Widget>[
                const SizedBox(height: LensBridgeSpacing.xs),
                Text(
                  description!,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
              const SizedBox(height: LensBridgeSpacing.md),
            ],
            child,
          ],
        ),
      ),
    );
  }
}
