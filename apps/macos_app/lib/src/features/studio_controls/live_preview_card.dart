import 'package:flutter/material.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

/// The phone's picture as the Mac receives it, in viewfinder glass. The
/// `Texture` shares `IOSurface` frames with no copy into Dart.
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

  /// Registered `FlutterTexture` ID (`<= 0` shows the standby slate).
  final int textureId;

  /// Session and camera telemetry.
  final TelemetrySnapshot telemetry;

  /// Whether the test pattern is running.
  final bool diagnosticActive;

  /// Whether to draw the Desk View framing guide.
  final bool showDeskViewGuides;

  /// Starts or stops the test pattern.
  final VoidCallback onToggleDiagnostic;

  @override
  Widget build(BuildContext context) {
    final live =
        textureId > 0 && (telemetry.phase.isStreaming || diagnosticActive);
    final consumers = telemetry.cmioConsumerCount;
    final consumersLabel = switch (consumers) {
      0 => 'No app using the camera',
      1 => 'Used by 1 app',
      _ => 'Used by $consumers apps',
    };

    return ViewfinderFrame(
      live: live,
      liveLabel: diagnosticActive ? 'Test pattern' : 'Live',
      topTrailing: _GlassToggle(
        label: diagnosticActive ? 'Stop test' : 'Test pattern',
        active: diagnosticActive,
        onTap: onToggleDiagnostic,
      ),
      osdLeading: Text(
        '${telemetry.requestedWidth}×${telemetry.requestedHeight}  '
        '${telemetry.requestedFps}p',
      ),
      osdTrailing: Text(consumersLabel),
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          if (live)
            Texture(textureId: textureId)
          else
            _StandbySlate(
              phone: telemetry.pairedDeviceName,
              connected: telemetry.phase != ContinuityPhase.idle,
            ),
          if (showDeskViewGuides) const _DeskViewGuide(),
        ],
      ),
    );
  }
}

/// A small button that sits on the viewfinder glass.
class _GlassToggle extends StatelessWidget {
  const _GlassToggle({
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = LensBridgeTokens.of(context);
    return Semantics(
      toggled: active,
      child: TextButton.icon(
        style: TextButton.styleFrom(
          backgroundColor: active ? tokens.focusMark : const Color(0xB3101214),
          foregroundColor: active ? tokens.onFocusMark : tokens.osdText,
          minimumSize: const Size(48, 40),
          padding: const EdgeInsets.symmetric(horizontal: LensBridgeSpacing.md),
        ),
        onPressed: onTap,
        icon: Icon(
          active ? Icons.stop_rounded : Icons.grid_view_rounded,
          size: 16,
        ),
        label: Text(label),
      ),
    );
  }
}

class _StandbySlate extends StatelessWidget {
  const _StandbySlate({required this.phone, required this.connected});

  final String? phone;
  final bool connected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = LensBridgeTokens.of(context);
    final (String title, String body) = phone != null && connected
        ? (
            '$phone is ready',
            'Choose LensBridge Camera in a video app to start the picture.',
          )
        : (
            'Waiting for your phone',
            'Open LensBridge on your phone, or pair one from Pair phone.',
          );

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        return Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(LensBridgeSpacing.xl),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (constraints.maxHeight >= 260) ...<Widget>[
                  BrandIllustration(
                    BrandIllustrationKind.mount,
                    width: 150,
                    ink: tokens.osdMuted,
                    fill: const Color(0xFF1C2024),
                  ),
                  const SizedBox(height: LensBridgeSpacing.md),
                ],
                Text(
                  title,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleLarge?.copyWith(
                    color: tokens.osdText,
                  ),
                ),
                const SizedBox(height: LensBridgeSpacing.xs),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 360),
                  child: Text(
                    body,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: tokens.osdMuted,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Trapezoid guide showing the desk area Desk View straightens.
class _DeskViewGuide extends StatelessWidget {
  const _DeskViewGuide();

  @override
  Widget build(BuildContext context) {
    final tokens = LensBridgeTokens.of(context);
    return IgnorePointer(
      child: CustomPaint(painter: _TrapezoidPainter(color: tokens.focusMark)),
    );
  }
}

class _TrapezoidPainter extends CustomPainter {
  const _TrapezoidPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    canvas.drawPath(
      Path()
        ..moveTo(w * 0.30, h * 0.40)
        ..lineTo(w * 0.70, h * 0.40)
        ..lineTo(w * 0.88, h * 0.86)
        ..lineTo(w * 0.12, h * 0.86)
        ..close(),
      Paint()
        ..color = color.withValues(alpha: 0.8)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
  }

  @override
  bool shouldRepaint(_TrapezoidPainter old) => old.color != color;
}
