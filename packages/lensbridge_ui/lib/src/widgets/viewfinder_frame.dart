import 'package:flutter/material.dart';

import '../theme/lensbridge_theme.dart';
import 'tally_indicator.dart';

/// The camera picture in viewfinder glass: frame-line corners, a tally light
/// while live, and an on-screen-display row along the bottom edge.
class ViewfinderFrame extends StatelessWidget {
  /// Creates a [ViewfinderFrame].
  const ViewfinderFrame({
    required this.child,
    this.aspectRatio = 16 / 9,
    this.live = false,
    this.liveLabel = 'Live',
    this.osdLeading,
    this.osdTrailing,
    this.topTrailing,
    super.key,
  });

  /// The picture (a `Texture`) or a standby slate.
  final Widget child;

  /// Width / height of the glass.
  final double aspectRatio;

  /// Shows the tally light and label in the top-left corner.
  final bool live;

  /// Text beside the tally light.
  final String liveLabel;

  /// Readout at the bottom-left, e.g. resolution and frame rate.
  final Widget? osdLeading;

  /// Readout at the bottom-right.
  final Widget? osdTrailing;

  /// Control in the top-right corner, e.g. a test-pattern toggle.
  final Widget? topTrailing;

  @override
  Widget build(BuildContext context) {
    final tokens = LensBridgeTokens.of(context);
    final osdStyle = LensBridgeTheme.tabularMetricStyle(
      Theme.of(context).textTheme.labelMedium,
    ).copyWith(color: tokens.osdText);

    return AspectRatio(
      aspectRatio: aspectRatio,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(LensBridgeRadii.viewfinder),
        child: ColoredBox(
          color: tokens.glass,
          child: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              child,
              IgnorePointer(
                child: CustomPaint(
                  painter: _FrameLinePainter(color: tokens.frameLine),
                ),
              ),
              if (live)
                Positioned(
                  left: LensBridgeSpacing.lg + 6,
                  top: LensBridgeSpacing.lg + 2,
                  child: _OsdPlate(
                    child: TallyIndicator(
                      state: TallyState.live,
                      label: liveLabel,
                      textColor: tokens.osdText,
                    ),
                  ),
                ),
              if (topTrailing != null)
                Positioned(
                  right: LensBridgeSpacing.md,
                  top: LensBridgeSpacing.md,
                  child: topTrailing!,
                ),
              if (osdLeading != null || osdTrailing != null)
                Positioned(
                  left: LensBridgeSpacing.lg + 6,
                  right: LensBridgeSpacing.lg + 6,
                  bottom: LensBridgeSpacing.md + 2,
                  child: DefaultTextStyle(
                    style: osdStyle,
                    child: Row(
                      children: <Widget>[
                        Expanded(
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: osdLeading == null
                                ? null
                                : _OsdPlate(child: osdLeading!),
                          ),
                        ),
                        if (osdTrailing != null) ...<Widget>[
                          const SizedBox(width: LensBridgeSpacing.sm),
                          _OsdPlate(child: osdTrailing!),
                        ],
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

/// A translucent plate that keeps OSD text readable over any picture.
class _OsdPlate extends StatelessWidget {
  const _OsdPlate({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: const Color(0xA6101214),
        borderRadius: BorderRadius.circular(LensBridgeRadii.segment),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: LensBridgeSpacing.sm,
          vertical: LensBridgeSpacing.xs,
        ),
        child: child,
      ),
    );
  }
}

class _FrameLinePainter extends CustomPainter {
  const _FrameLinePainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final arm = (size.shortestSide * 0.09).clamp(14.0, 34.0);
    const inset = 12.0;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.square;
    final r = Rect.fromLTRB(
      inset,
      inset,
      size.width - inset,
      size.height - inset,
    );
    for (final (x, y, dx, dy) in <(double, double, double, double)>[
      (r.left, r.top, 1, 1),
      (r.right, r.top, -1, 1),
      (r.left, r.bottom, 1, -1),
      (r.right, r.bottom, -1, -1),
    ]) {
      canvas.drawPath(
        Path()
          ..moveTo(x, y + dy * arm)
          ..lineTo(x, y)
          ..lineTo(x + dx * arm, y),
        paint,
      );
    }
    // Centre cross, the way a viewfinder marks the optical axis.
    final c = size.center(Offset.zero);
    final cross = Paint()
      ..color = color.withValues(alpha: color.a * 0.55)
      ..strokeWidth = 1.5;
    canvas
      ..drawLine(c.translate(-7, 0), c.translate(7, 0), cross)
      ..drawLine(c.translate(0, -7), c.translate(0, 7), cross);
  }

  @override
  bool shouldRepaint(_FrameLinePainter old) => old.color != color;
}
