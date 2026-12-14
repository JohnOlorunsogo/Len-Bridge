import 'package:flutter/material.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

/// Zero-copy `FlutterTexture` preview viewport sharing `IOSurface` frames
/// directly from `VideoToolbox` / `FrameProcessorPipeline` without copying
/// pixel bytes into the Dart heap.
class LivePreviewCard extends StatelessWidget {
  /// Creates a [LivePreviewCard].
  const LivePreviewCard({
    required this.textureId,
    required this.telemetry,
    required this.diagnosticActive,
    required this.showDeskViewGuides,
    required this.onToggleDiagnostic,
    super.key,
  });

  /// Registered `FlutterTexture` ID (`< 0` renders standby studio slate).
  final int textureId;

  /// Current Continuity session & camera telemetry.
  final TelemetrySnapshot telemetry;

  /// Whether the synthetic `IOSurface` diagnostic pattern is running.
  final bool diagnosticActive;

  /// Whether to overlay Desk View trapezoid framing guides.
  final bool showDeskViewGuides;

  /// Callback toggling the `IOSurface` diagnostic test stream.
  final VoidCallback onToggleDiagnostic;

  @override
  Widget build(BuildContext context) {
    final hasLiveSurface =
        textureId >= 0 && (telemetry.phase.isStreaming || diagnosticActive);
    final peerLabel = telemetry.pairedDeviceName ?? 'Awaiting Android Camera';
    final formatLabel =
        '${telemetry.requestedWidth}x${telemetry.requestedHeight}'
        '@${telemetry.requestedFps}';

    return HairlineSectionCard(
      title: 'Zero-Copy IOSurface Preview · $peerLabel',
      trailing: _DiagnosticTogglePill(
        active: diagnosticActive,
        onTap: onToggleDiagnostic,
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 260),
          child: AspectRatio(
            aspectRatio: 16 / 9,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  if (hasLiveSurface)
                    Texture(textureId: textureId)
                  else
                    _StandbySlateBackdrop(
                      peerLabel: peerLabel,
                      formatLabel: formatLabel,
                      consumerCount: telemetry.cmioConsumerCount,
                    ),
                  if (showDeskViewGuides) const _DeskViewGuideOverlay(),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DiagnosticTogglePill extends StatelessWidget {
  const _DiagnosticTogglePill({required this.active, required this.onTap});

  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bg = active ? scheme.primary : Colors.transparent;
    final fg = active ? scheme.onPrimary : scheme.onSurface;
    final label = active ? 'Stop Test Feed' : 'Test Feed';

    return Semantics(
      button: true,
      toggled: active,
      label: '$label diagnostic IOSurface video pattern',
      excludeSemantics: true,
      child: Material(
        color: bg,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: active ? scheme.primary : scheme.outline),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 56, minHeight: 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: LensBridgeSpacing.md,
                vertical: LensBridgeSpacing.sm,
              ),
              child: Center(
                widthFactor: 1,
                child: Text(
                  label,
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                    color: fg,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _StandbySlateBackdrop extends StatelessWidget {
  const _StandbySlateBackdrop({
    required this.peerLabel,
    required this.formatLabel,
    required this.consumerCount,
  });

  final String peerLabel;
  final String formatLabel;
  final int consumerCount;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final consumersLabel = consumerCount == 1
        ? '1 app reading LensBridge Camera'
        : '$consumerCount apps reading LensBridge Camera';

    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[Color(0xFF0F172A), Color(0xFF1E293B)],
        ),
      ),
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(LensBridgeSpacing.lg),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              const Icon(
                Icons.videocam_outlined,
                color: Color(0xFFF8FAFC),
                size: 36,
              ),
              const SizedBox(height: LensBridgeSpacing.sm),
              Text(
                peerLabel,
                textAlign: TextAlign.center,
                style: theme.textTheme.titleMedium?.copyWith(
                  color: const Color(0xFFF8FAFC),
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: LensBridgeSpacing.xs),
              Text(
                '$formatLabel · $consumersLabel',
                textAlign: TextAlign.center,
                style: LensBridgeTheme.tabularMetricStyle(
                  theme.textTheme.bodySmall,
                ).copyWith(color: const Color(0xFFCBD5E1)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DeskViewGuideOverlay extends StatelessWidget {
  const _DeskViewGuideOverlay();

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border.all(
            color: const Color(0xFF6EE7B7).withValues(alpha: 0.7),
            width: 2,
          ),
        ),
        child: const Align(
          alignment: Alignment.bottomCenter,
          child: Padding(
            padding: EdgeInsets.all(LensBridgeSpacing.sm),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: Color(0xCC0F172A),
                borderRadius: BorderRadius.all(Radius.circular(8)),
              ),
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: LensBridgeSpacing.md,
                  vertical: LensBridgeSpacing.xs,
                ),
                child: Text(
                  'Desk View 0.5x Ultra-Wide Homography Active',
                  style: TextStyle(
                    color: Color(0xFFF8FAFC),
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
