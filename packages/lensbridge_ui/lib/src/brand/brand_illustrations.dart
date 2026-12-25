import 'package:flutter/material.dart';

import '../theme/lensbridge_theme.dart';

/// Line illustrations for empty and setup states, drawn in the theme's colours.
enum BrandIllustrationKind {
  /// A phone scanning the QR code on a laptop screen.
  pairing,

  /// A phone clipped to the top of a laptop lid, streaming.
  mount,

  /// A phone joined to a laptop by a USB-C cable.
  cable,
}

/// Paints a [BrandIllustrationKind] at a fixed 4:3 aspect ratio.
class BrandIllustration extends StatelessWidget {
  /// Creates a [BrandIllustration].
  const BrandIllustration(
    this.kind, {
    this.width = 220,
    this.ink,
    this.fill,
    super.key,
  });

  /// Which illustration to draw.
  final BrandIllustrationKind kind;

  /// Width in logical pixels; height is three quarters of it.
  final double width;

  /// Line colour; defaults to the theme's `onSurface`.
  final Color? ink;

  /// Device face colour; defaults to the theme's `surfaceContainerHigh`.
  final Color? fill;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final tokens = LensBridgeTokens.of(context);
    return ExcludeSemantics(
      child: CustomPaint(
        size: Size(width, width * 0.75),
        painter: _IllustrationPainter(
          kind: kind,
          ink: ink ?? scheme.onSurface,
          fill: fill ?? scheme.surfaceContainerHigh,
          accent: tokens.focusMark,
          tally: tokens.tally,
        ),
      ),
    );
  }
}

class _IllustrationPainter extends CustomPainter {
  const _IllustrationPainter({
    required this.kind,
    required this.ink,
    required this.fill,
    required this.accent,
    required this.tally,
  });

  final BrandIllustrationKind kind;
  final Color ink;
  final Color fill;
  final Color accent;
  final Color tally;

  @override
  void paint(Canvas canvas, Size size) {
    // Drawn on a 400 x 300 grid, scaled to fit.
    canvas.scale(size.width / 400, size.height / 300);
    final line = Paint()
      ..color = ink
      ..style = PaintingStyle.stroke
      ..strokeWidth = 4
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final face = Paint()..color = fill;
    final accentLine = Paint()
      ..color = accent
      ..style = PaintingStyle.stroke
      ..strokeWidth = 5
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    switch (kind) {
      case BrandIllustrationKind.pairing:
        _laptop(canvas, const Rect.fromLTWH(40, 40, 250, 160), line, face);
        _qr(canvas, const Rect.fromLTWH(120, 70, 90, 90), ink);
        _phone(canvas, const Rect.fromLTWH(250, 110, 100, 170), line, face);
        _corners(canvas, const Rect.fromLTWH(266, 138, 68, 80), accentLine);
        _qr(canvas, const Rect.fromLTWH(282, 154, 36, 36), ink);
      case BrandIllustrationKind.mount:
        _laptop(canvas, const Rect.fromLTWH(70, 80, 260, 160), line, face);
        // Phone in landscape on the lid, held by a clip.
        final phone = RRect.fromRectAndRadius(
          const Rect.fromLTWH(140, 22, 120, 62),
          const Radius.circular(12),
        );
        canvas
          ..drawRRect(phone, face)
          ..drawRRect(phone, line)
          ..drawLine(const Offset(186, 84), const Offset(186, 98), line)
          ..drawLine(const Offset(214, 84), const Offset(214, 98), line)
          ..drawCircle(const Offset(200, 53), 11, line)
          ..drawCircle(const Offset(242, 36), 5, Paint()..color = tally);
        _corners(canvas, const Rect.fromLTWH(150, 108, 100, 70), accentLine);
        _person(canvas, const Offset(200, 166), line);
      case BrandIllustrationKind.cable:
        _laptop(canvas, const Rect.fromLTWH(30, 60, 230, 150), line, face);
        _phone(canvas, const Rect.fromLTWH(290, 80, 80, 140), line, face);
        canvas.drawPath(
          Path()
            ..moveTo(330, 220)
            ..cubicTo(330, 270, 250, 270, 240, 236)
            ..lineTo(240, 226),
          accentLine,
        );
        canvas.drawCircle(const Offset(330, 108), 9, line);
    }
  }

  void _laptop(Canvas canvas, Rect screen, Paint line, Paint face) {
    final lid = RRect.fromRectAndRadius(screen, const Radius.circular(12));
    canvas
      ..drawRRect(lid, face)
      ..drawRRect(lid, line);
    final base = Path()
      ..moveTo(screen.left - 24, screen.bottom + 22)
      ..lineTo(screen.right + 24, screen.bottom + 22)
      ..lineTo(screen.right + 6, screen.bottom)
      ..lineTo(screen.left - 6, screen.bottom)
      ..close();
    canvas
      ..drawPath(base, face)
      ..drawPath(base, line);
  }

  void _phone(Canvas canvas, Rect body, Paint line, Paint face) {
    final r = RRect.fromRectAndRadius(body, const Radius.circular(16));
    canvas
      ..drawRRect(r, face)
      ..drawRRect(r, line)
      ..drawLine(
        Offset(body.center.dx - 12, body.top + 12),
        Offset(body.center.dx + 12, body.top + 12),
        line,
      );
  }

  void _corners(Canvas canvas, Rect r, Paint paint) {
    const arm = 14.0;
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
  }

  void _qr(Canvas canvas, Rect r, Color color) {
    final cell = r.width / 7;
    final paint = Paint()..color = color;
    const pattern = <String>[
      '###.###',
      '#.#.#.#',
      '###..##',
      '...#...',
      '###.#.#',
      '#.#..#.',
      '###.##.',
    ];
    for (var y = 0; y < pattern.length; y++) {
      for (var x = 0; x < pattern[y].length; x++) {
        if (pattern[y][x] == '#') {
          canvas.drawRect(
            Rect.fromLTWH(
              r.left + x * cell,
              r.top + y * cell,
              cell * 0.9,
              cell * 0.9,
            ),
            paint,
          );
        }
      }
    }
  }

  void _person(Canvas canvas, Offset chin, Paint line) {
    canvas
      ..drawCircle(chin.translate(0, -26), 17, line)
      ..drawArc(
        Rect.fromCenter(center: chin.translate(0, 24), width: 64, height: 44),
        3.3,
        2.8,
        false,
        line,
      );
  }

  @override
  bool shouldRepaint(_IllustrationPainter old) =>
      old.kind != kind ||
      old.ink != ink ||
      old.fill != fill ||
      old.accent != accent ||
      old.tally != tally;
}
