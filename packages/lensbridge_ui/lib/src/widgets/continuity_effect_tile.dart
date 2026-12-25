import 'package:flutter/material.dart';

import '../theme/lensbridge_theme.dart';

/// An on/off row for a video effect: icon, name, one-line description and a
/// switch. The whole row is the tap target.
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

  /// Leading icon.
  final IconData icon;

  /// Effect name.
  final String title;

  /// What the effect does, in one line.
  final String subtitle;

  /// Whether the effect is on.
  final bool enabled;

  /// Called with the new value when toggled.
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final tokens = LensBridgeTokens.of(context);

    return Semantics(
      toggled: enabled,
      button: true,
      label: '$title. $subtitle',
      excludeSemantics: true,
      child: InkWell(
        borderRadius: BorderRadius.circular(LensBridgeRadii.control),
        onTap: () => onChanged(!enabled),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 56),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: LensBridgeSpacing.sm,
              vertical: LensBridgeSpacing.sm,
            ),
            child: Row(
              children: <Widget>[
                AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: enabled
                        ? tokens.focusMark
                        : scheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(
                      LensBridgeRadii.segment,
                    ),
                  ),
                  child: Icon(
                    icon,
                    size: 20,
                    color: enabled ? tokens.onFocusMark : scheme.onSurface,
                  ),
                ),
                const SizedBox(width: LensBridgeSpacing.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(title, style: theme.textTheme.titleSmall),
                      const SizedBox(height: 2),
                      Text(subtitle, style: theme.textTheme.bodySmall),
                    ],
                  ),
                ),
                const SizedBox(width: LensBridgeSpacing.sm),
                ExcludeFocus(
                  child: Switch(value: enabled, onChanged: onChanged),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
