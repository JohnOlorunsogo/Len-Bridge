import 'package:flutter/material.dart';

import '../theme/lensbridge_theme.dart';

/// How a [StatusNotice] should read.
enum StatusTone {
  /// Neutral progress or information.
  info,

  /// Something needs the user's attention before it will work.
  warning,

  /// Something worked.
  success,
}

/// A full-width notice with an icon, a message and an optional action.
class StatusNotice extends StatelessWidget {
  /// Creates a [StatusNotice].
  const StatusNotice({
    required this.message,
    this.tone = StatusTone.info,
    this.title,
    this.action,
    super.key,
  });

  /// What happened or what to do.
  final String message;

  /// Optional bold first line.
  final String? title;

  /// Icon and accent.
  final StatusTone tone;

  /// Optional button, e.g. "Set up camera".
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final tokens = LensBridgeTokens.of(context);
    final (IconData icon, Color accent) = switch (tone) {
      StatusTone.info => (Icons.info_outline_rounded, scheme.onSurfaceVariant),
      StatusTone.warning => (Icons.error_outline_rounded, tokens.focusMark),
      StatusTone.success => (
        Icons.check_circle_outline_rounded,
        tokens.healthy,
      ),
    };

    return Semantics(
      liveRegion: true,
      container: true,
      child: Container(
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: scheme.surfaceContainer,
          borderRadius: BorderRadius.circular(LensBridgeRadii.panel),
          border: Border.all(color: scheme.outlineVariant),
        ),
        child: IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              ColoredBox(color: accent, child: const SizedBox(width: 4)),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.all(LensBridgeSpacing.md),
                  child: Wrap(
                    spacing: LensBridgeSpacing.md,
                    runSpacing: LensBridgeSpacing.sm,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    alignment: WrapAlignment.spaceBetween,
                    children: <Widget>[
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 640),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Icon(icon, size: 20, color: scheme.onSurface),
                            const SizedBox(width: LensBridgeSpacing.sm),
                            Flexible(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: <Widget>[
                                  if (title != null)
                                    Text(
                                      title!,
                                      style: theme.textTheme.titleSmall,
                                    ),
                                  Text(
                                    message,
                                    style: theme.textTheme.bodyMedium,
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (action != null) action!,
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
