import 'package:flutter/material.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

import '../../../state/capture_orientation.dart';

/// The phone's camera preview in viewfinder glass, or a standby slate while
/// no app on the Mac is using the camera.
class PhoneViewfinder extends StatelessWidget {
  /// Creates a [PhoneViewfinder].
  const PhoneViewfinder({
    required this.textureId,
    required this.telemetry,
    required this.orientation,
    super.key,
  });

  /// Preview texture, `< 0` before the camera surface exists.
  final int textureId;

  /// Live stream telemetry.
  final TelemetrySnapshot telemetry;

  /// The user's orientation choice, mirrored on the preview.
  final CaptureOrientation orientation;

  @override
  Widget build(BuildContext context) {
    final live = textureId >= 0 && telemetry.phase.isStreaming;
    final tokens = LensBridgeTokens.of(context);
    final portrait = orientation.lock == CaptureOrientationLock.portrait;

    return ViewfinderFrame(
      aspectRatio: portrait ? 3 / 4 : 16 / 9,
      live: live,
      osdLeading: live
          ? Text(
              '${telemetry.requestedWidth}×${telemetry.requestedHeight}  '
              '${telemetry.requestedFps}p',
            )
          : null,
      osdTrailing: live && orientation.degrees != 0
          ? Text('Rotated ${orientation.degrees}°')
          : null,
      child: live
          ? FittedBox(
              child: RotatedBox(
                quarterTurns: orientation.quarterTurns,
                child: SizedBox(
                  width: 1600,
                  height: 900,
                  child: Texture(textureId: textureId),
                ),
              ),
            )
          : _StandbySlate(tokens: tokens),
    );
  }
}

class _StandbySlate extends StatelessWidget {
  const _StandbySlate({required this.tokens});

  final LensBridgeTokens tokens;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final roomy = constraints.maxHeight >= 200;
        return Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(LensBridgeSpacing.xl),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (roomy) ...<Widget>[
                  BrandIllustration(
                    BrandIllustrationKind.mount,
                    width: 132,
                    ink: tokens.osdMuted,
                    fill: const Color(0xFF1C2024),
                  ),
                  const SizedBox(height: LensBridgeSpacing.sm),
                ],
                Text(
                  'Camera is off',
                  style: theme.textTheme.titleMedium?.copyWith(
                    color: tokens.osdText,
                  ),
                ),
                const SizedBox(height: LensBridgeSpacing.xs),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 300),
                  child: Text(
                    'It turns on when an app on your Mac opens '
                    'LensBridge Camera.',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodySmall?.copyWith(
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
