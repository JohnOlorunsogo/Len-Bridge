import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/lensbridge_theme.dart';

/// The LensBridge mark: a lens inside viewfinder frame-line corners, with a
/// tally dot. The app icons are rendered from this same painter.
class LensBridgeMark extends StatelessWidget {
  /// Creates a [LensBridgeMark] of [size] logical pixels.
  const LensBridgeMark({this.size = 32, this.semanticLabel, super.key});

  /// Width and height.
  final double size;

  /// Accessibility label; `null` hides the mark from screen readers.
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final mark = CustomPaint(
      size: Size.square(size),
      painter: const LensBridgeMarkPainter(),
    );
    if (semanticLabel == null) {
      return ExcludeSemantics(child: mark);
    }
    return Semantics(image: true, label: semanticLabel, child: mark);
  }
}

/// Paints the mark on a graphite tile filling the canvas.
class LensBridgeMarkPainter extends CustomPainter {
  /// Creates a [LensBridgeMarkPainter].
  const LensBridgeMarkPainter({
    this.tile = true,
    this.tileRadius = 0.23,
    this.monochrome,
  });

  /// Whether to paint the graphite tile behind the mark.
  final bool tile;

  /// Tile corner radius as a fraction of the side.
  final double tileRadius;

  /// Paints every stroke in this one colour with no glass fill, for
  /// Android's themed (monochrome) launcher icon.
  final Color? monochrome;

  @override
  void paint(Canvas canvas, Size size) {
    final s = math.min(size.width, size.height);
    final o = Offset((size.width - s) / 2, (size.height - s) / 2);
    Offset p(double x, double y) => o + Offset(x * s, y * s);

    if (tile) {
      final rect = Rect.fromLTWH(o.dx, o.dy, s, s);
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, Radius.circular(s * tileRadius)),
        Paint()
          ..shader = const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: <Color>[Color(0xFF2A2F34), LensBridgePalette.graphite],
          ).createShader(rect),
      );
    }

    final mono = monochrome;

    // Frame-line corners.
    final corner = Paint()
      ..color = mono ?? LensBridgePalette.focusYellow
      ..style = PaintingStyle.stroke
      ..strokeWidth = s * 0.055
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    const inset = 0.16;
    const arm = 0.15;
    for (final (cx, cy, dx, dy) in <(double, double, double, double)>[
      (inset, inset, 1, 1),
      (1 - inset, inset, -1, 1),
      (inset, 1 - inset, 1, -1),
      (1 - inset, 1 - inset, -1, -1),
    ]) {
      canvas.drawPath(
        Path()
          ..moveTo(p(cx, cy + dy * arm).dx, p(cx, cy + dy * arm).dy)
          ..lineTo(p(cx, cy).dx, p(cx, cy).dy)
          ..lineTo(p(cx + dx * arm, cy).dx, p(cx + dx * arm, cy).dy),
        corner,
      );
    }

    // Lens barrel, glass and aperture.
    final c = p(0.5, 0.5);
    canvas.drawCircle(
      c,
      s * 0.235,
      Paint()
        ..color = mono ?? LensBridgePalette.paint
        ..style = PaintingStyle.stroke
        ..strokeWidth = s * 0.05,
    );
    if (mono != null) {
      canvas
        ..drawCircle(
          c,
          s * 0.105,
          Paint()
            ..color = mono
            ..style = PaintingStyle.stroke
            ..strokeWidth = s * 0.035,
        )
        ..drawCircle(p(0.745, 0.255), s * 0.04, Paint()..color = mono);
      return;
    }
    final glassRect = Rect.fromCircle(center: c, radius: s * 0.205);
    canvas.drawCircle(
      c,
      s * 0.205,
      Paint()
        ..shader = const RadialGradient(
          center: Alignment(-0.3, -0.35),
          radius: 0.95,
          colors: <Color>[Color(0xFF3B4A5A), Color(0xFF0C0E10)],
        ).createShader(glassRect),
    );
    canvas.drawCircle(
      c,
      s * 0.105,
      Paint()
        ..color = const Color(0xFF52616F)
        ..style = PaintingStyle.stroke
        ..strokeWidth = s * 0.02,
    );
    canvas.drawArc(
      Rect.fromCircle(center: c, radius: s * 0.155),
      math.pi * 1.08,
      math.pi * 0.42,
      false,
      Paint()
        ..color = const Color(0xB3ECEDE9)
        ..style = PaintingStyle.stroke
        ..strokeWidth = s * 0.03
        ..strokeCap = StrokeCap.round,
    );

    // Tally dot.
    canvas.drawCircle(
      p(0.745, 0.255),
      s * 0.04,
      Paint()..color = LensBridgePalette.tally,
    );
  }

  @override
  bool shouldRepaint(LensBridgeMarkPainter oldDelegate) =>
      oldDelegate.tile != tile ||
      oldDelegate.tileRadius != tileRadius ||
      oldDelegate.monochrome != monochrome;
}

/// The mark followed by the "LensBridge" wordmark in Archivo Expanded.
class LensBridgeWordmark extends StatelessWidget {
  /// Creates a [LensBridgeWordmark].
  const LensBridgeWordmark({this.markSize = 28, super.key});

  /// Size of the mark; the type scales with it.
  final double markSize;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      header: true,
      label: 'LensBridge',
      excludeSemantics: true,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          LensBridgeMark(size: markSize),
          SizedBox(width: markSize * 0.36),
          // A logotype keeps its size when the user enlarges text.
          Flexible(
            child: Text(
              'LensBridge',
              maxLines: 1,
              overflow: TextOverflow.fade,
              softWrap: false,
              textScaler: TextScaler.noScaling,
              style: theme.textTheme.titleLarge?.copyWith(
                fontSize: markSize * 0.64,
                letterSpacing: -0.2,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
