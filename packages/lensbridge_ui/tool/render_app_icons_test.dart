// Renders the Android and macOS app icons from [LensBridgeMarkPainter].
//
// Run from packages/lensbridge_ui after changing the mark:
//   flutter test tool/render_app_icons_test.dart
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

const String _android = '../../apps/android_app/android/app/src/main/res';
const String _macos =
    '../../apps/macos_app/macos/Runner/Assets.xcassets/AppIcon.appiconset';

/// Android density buckets and their scale relative to mdpi.
const Map<String, double> _densities = <String, double>{
  'mdpi': 1,
  'hdpi': 1.5,
  'xhdpi': 2,
  'xxhdpi': 3,
  'xxxhdpi': 4,
};

Future<void> _write(
  String path,
  int px,
  void Function(Canvas, Size) paint,
) async {
  final recorder = ui.PictureRecorder();
  final size = Size.square(px.toDouble());
  paint(Canvas(recorder), size);
  final image = await recorder.endRecording().toImage(px, px);
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  File(path)
    ..createSync(recursive: true)
    ..writeAsBytesSync(png!.buffer.asUint8List());
}

/// Paints [painter] into the centre [fraction] of the canvas.
void Function(Canvas, Size) _inset(CustomPainter painter, double fraction) =>
    (Canvas canvas, Size size) {
      final side = size.width * fraction;
      final offset = (size.width - side) / 2;
      canvas
        ..save()
        ..translate(offset, offset);
      painter.paint(canvas, Size.square(side));
      canvas.restore();
    };

void main() {
  test('render app icons', () async {
    for (final MapEntry(key: bucket, value: scale) in _densities.entries) {
      // Legacy square icon (API < 26) and the splash mark.
      await _write(
        '$_android/mipmap-$bucket/ic_launcher.png',
        (48 * scale).round(),
        _inset(const LensBridgeMarkPainter(), 0.92),
      );
      // Adaptive icon layers (API 26+): 108 dp canvas, 66 dp safe zone.
      await _write(
        '$_android/mipmap-$bucket/ic_launcher_foreground.png',
        (108 * scale).round(),
        _inset(const LensBridgeMarkPainter(tile: false), 0.80),
      );
      await _write(
        '$_android/mipmap-$bucket/ic_launcher_monochrome.png',
        (108 * scale).round(),
        _inset(
          const LensBridgeMarkPainter(tile: false, monochrome: Colors.white),
          0.80,
        ),
      );
    }

    // macOS: the tile sits inside Apple's 824/1024 icon grid with a soft shadow.
    for (final px in <int>[16, 32, 64, 128, 256, 512, 1024]) {
      await _write('$_macos/app_icon_$px.png', px, (Canvas canvas, Size size) {
        final side = size.width * 824 / 1024;
        final offset = (size.width - side) / 2;
        final tile = RRect.fromRectAndRadius(
          Rect.fromLTWH(offset, offset + size.width * 0.01, side, side),
          Radius.circular(side * 0.225),
        );
        canvas.drawRRect(
          tile.shift(Offset(0, size.width * 0.012)),
          Paint()
            ..color = const Color(0x55000000)
            ..maskFilter = MaskFilter.blur(BlurStyle.normal, size.width * 0.02),
        );
        canvas
          ..save()
          ..translate(offset, offset + size.width * 0.01);
        const LensBridgeMarkPainter(
          tileRadius: 0.225,
        ).paint(canvas, Size.square(side));
        canvas.restore();
      });
    }
  });
}
