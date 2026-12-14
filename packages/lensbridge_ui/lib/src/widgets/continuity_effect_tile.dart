import 'package:flutter/material.dart';

import '../theme/lensbridge_theme.dart';

/// Accessible toggle card for Mac-side Continuity AI & Metal effects
/// (`Portrait Bokeh`, `Studio Light`, `Center Stage`, `Desk View`, `4K Super-Res`).
class ContinuityEffectTile extends StatelessWidget {
  /// Creates a [ContinuityEffectTile].
  const ContinuityEffectTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.enabled,
    required this.onChanged,
    super.key,
  });

  /// Leading studio effect icon.
  final IconData icon;

  /// Primary effect label.
  final String title;

  /// Short capability explanation.
  final String subtitle;

  /// Whether this Continuity effect is currently active.
  final bool enabled;

  /// Callback fired when toggled.
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final bg = enabled
        ? scheme.primaryContainer
        : (scheme.brightness == Brightness.dark
              ? const Color(0xFF111827)
              : const Color(0xFFFFFFFF));
    final fg = enabled ? scheme.onPrimaryContainer : scheme.onSurface;
    final subFg = enabled ? scheme.onPrimaryContainer : scheme.onSurfaceVariant;

    return Semantics(
      button: true,
      toggled: enabled,
      label: '$title, $subtitle',
      excludeSemantics: true,
      child: Material(
        color: bg,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(
            color: enabled ? scheme.primary : scheme.outlineVariant,
          ),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: () => onChanged(!enabled),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 48, minHeight: 56),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: LensBridgeSpacing.lg,
                vertical: LensBridgeSpacing.md,
              ),
              child: Row(
                children: <Widget>[
                  Icon(icon, color: fg, size: 22),
                  const SizedBox(width: LensBridgeSpacing.md),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          title,
                          style: theme.textTheme.titleSmall?.copyWith(
                            color: fg,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: subFg,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: LensBridgeSpacing.sm),
                  Icon(
                    enabled
                        ? Icons.check_circle_rounded
                        : Icons.radio_button_unchecked_rounded,
                    color: enabled ? scheme.primary : scheme.outline,
                    size: 22,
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
