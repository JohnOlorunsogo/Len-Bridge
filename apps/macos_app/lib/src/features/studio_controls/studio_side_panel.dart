import 'package:flutter/material.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

/// Lens, exposure, phone light and screen controls.
class PhoneControlsPanel extends StatelessWidget {
  /// Creates a [PhoneControlsPanel].
  const PhoneControlsPanel({
    required this.telemetry,
    required this.lenses,
    required this.onSelectLens,
    required this.onStepEv,
    required this.onResetEv,
    required this.onToggleTorch,
    required this.onToggleOledBlackout,
    super.key,
  });

  /// Live telemetry (zoom, EV, torch, blackout).
  final TelemetrySnapshot telemetry;

  /// Lenses the phone reported.
  final List<CameraLensInfo> lenses;

  /// Switches lens.
  final ValueChanged<CameraLensInfo> onSelectLens;

  /// Changes exposure by a step.
  final ValueChanged<double> onStepEv;

  /// Resets exposure to 0.
  final VoidCallback onResetEv;

  /// Turns the phone's torch on or off.
  final VoidCallback onToggleTorch;

  /// Blacks out the phone's screen or wakes it.
  final VoidCallback onToggleOledBlackout;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ev = telemetry.exposureEv;
    final evText = '${ev > 0 ? '+' : ''}${ev.toStringAsFixed(1)} EV';

    return HairlineSectionCard(
      title: 'Phone camera',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text('Lens', style: theme.textTheme.labelMedium),
          const SizedBox(height: LensBridgeSpacing.sm),
          OpticalLensSelector(
            lenses: lenses,
            activeZoomRatio: telemetry.activeZoomRatio,
            activeLensId: telemetry.activeLensId,
            onSelectLens: onSelectLens,
          ),
          const SizedBox(height: LensBridgeSpacing.lg),
          Text('Exposure', style: theme.textTheme.labelMedium),
          const SizedBox(height: LensBridgeSpacing.sm),
          Wrap(
            spacing: LensBridgeSpacing.sm,
            runSpacing: LensBridgeSpacing.sm,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              OutlinedButton(
                onPressed: () => onStepEv(-0.5),
                child: Text(
                  '−0.5 EV',
                  semanticsLabel: 'Darker by half a stop',
                  style: LensBridgeTheme.tabularMetricStyle(null),
                ),
              ),
              Tooltip(
                message: 'Reset exposure',
                child: TextButton(
                  onPressed: ev == 0 ? null : onResetEv,
                  child: Text(
                    evText,
                    style: LensBridgeTheme.tabularMetricStyle(
                      theme.textTheme.titleSmall,
                    ),
                  ),
                ),
              ),
              OutlinedButton(
                onPressed: () => onStepEv(0.5),
                child: Text(
                  '+0.5 EV',
                  semanticsLabel: 'Brighter by half a stop',
                  style: LensBridgeTheme.tabularMetricStyle(null),
                ),
              ),
            ],
          ),
          const SizedBox(height: LensBridgeSpacing.md),
          const Divider(),
          const SizedBox(height: LensBridgeSpacing.xs),
          ContinuityEffectTile(
            icon: telemetry.torchEnabled
                ? Icons.flashlight_on_rounded
                : Icons.flashlight_off_rounded,
            title: 'Torch',
            subtitle: "Lights the scene with the phone's flash",
            enabled: telemetry.torchEnabled,
            onChanged: (_) => onToggleTorch(),
          ),
          ContinuityEffectTile(
            icon: Icons.nightlight_round,
            title: 'Black out phone screen',
            subtitle: 'Saves battery and avoids burn-in while docked',
            enabled: telemetry.oledBlackoutEnabled,
            onChanged: (_) => onToggleOledBlackout(),
          ),
        ],
      ),
    );
  }
}

/// Video effects processed on the Mac.
class EffectsPanel extends StatelessWidget {
  /// Creates an [EffectsPanel].
  const EffectsPanel({
    required this.effects,
    required this.onEffectsChanged,
    super.key,
  });

  /// Current effect settings.
  final VideoEffectsConfig effects;

  /// Called with the updated settings.
  final ValueChanged<VideoEffectsConfig> onEffectsChanged;

  @override
  Widget build(BuildContext context) {
    final e = effects;
    return HairlineSectionCard(
      title: 'Effects',
      description: 'Processed on this Mac, so the phone stays cool.',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          ContinuityEffectTile(
            icon: Icons.portrait_rounded,
            title: 'Portrait blur',
            subtitle: 'Softens the background behind you',
            enabled: e.portraitBokeh,
            onChanged: (bool v) =>
                onEffectsChanged(e.copyWith(portraitBokeh: v)),
          ),
          ContinuityEffectTile(
            icon: Icons.wb_incandescent_outlined,
            title: 'Studio Light',
            subtitle: 'Brightens your face and dims the background',
            enabled: e.studioLight,
            onChanged: (bool v) => onEffectsChanged(e.copyWith(studioLight: v)),
          ),
          ContinuityEffectTile(
            icon: Icons.center_focus_strong_rounded,
            title: 'Center Stage',
            subtitle: 'Keeps you in frame as you move',
            enabled: e.centerStage,
            onChanged: (bool v) => onEffectsChanged(e.copyWith(centerStage: v)),
          ),
          ContinuityEffectTile(
            icon: Icons.table_restaurant_outlined,
            title: 'Desk View',
            subtitle: 'Shows your desk from above with the 0.5x lens',
            enabled: e.deskView,
            onChanged: (bool v) => onEffectsChanged(e.copyWith(deskView: v)),
          ),
          ContinuityEffectTile(
            icon: Icons.hd_outlined,
            title: '4K upscaling',
            subtitle: 'Sharpens 1080p video to 4K',
            enabled: e.superResolution4k,
            onChanged: (bool v) =>
                onEffectsChanged(e.copyWith(superResolution4k: v)),
          ),
          ContinuityEffectTile(
            icon: Icons.flip_rounded,
            title: 'Mirror video',
            subtitle: 'Flips the picture left to right',
            enabled: e.mirrorHorizontal,
            onChanged: (bool v) =>
                onEffectsChanged(e.copyWith(mirrorHorizontal: v)),
          ),
        ],
      ),
    );
  }
}
