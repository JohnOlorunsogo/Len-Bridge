import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

import '../../state/macos_studio_providers.dart';
import 'live_preview_card.dart';

/// Primary Continuity Studio panel providing zero-copy live preview, real-time
/// telemetry, optical lens switching, EV/torch/blackout hardware controls, and
/// Apple Neural Engine / Metal video effects.
class StudioControlsView extends ConsumerWidget {
  /// Creates a [StudioControlsView].
  const StudioControlsView({this.compact = false, super.key});

  /// Renders a single-column layout when displayed in Menu Bar compact mode.
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final textureId = ref.watch(
      macStudioProvider.select((MacStudioState s) => s.previewTextureId),
    );
    final telemetry = ref.watch(
      macStudioProvider.select((MacStudioState s) => s.telemetry),
    );
    final effects = ref.watch(
      macStudioProvider.select((MacStudioState s) => s.effects),
    );
    final diagnosticActive = ref.watch(
      macStudioProvider.select((MacStudioState s) => s.diagnosticFeedEnabled),
    );
    final ctrl = ref.read(macStudioProvider.notifier);

    return SingleChildScrollView(
      padding: EdgeInsets.all(
        compact ? LensBridgeSpacing.md : LensBridgeSpacing.xl,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          LivePreviewCard(
            textureId: textureId,
            telemetry: telemetry,
            diagnosticActive: diagnosticActive,
            showDeskViewGuides: effects.deskView,
            onToggleDiagnostic: () => unawaited(ctrl.toggleDiagnosticPattern()),
          ),
          const SizedBox(height: LensBridgeSpacing.lg),
          HairlineSectionCard(
            title: 'Continuity Link Telemetry',
            child: TelemetryPillStrip(snapshot: telemetry),
          ),
          const SizedBox(height: LensBridgeSpacing.lg),
          _HardwareControlsCard(
            telemetry: telemetry,
            onSelectLens: ctrl.selectOpticalLens,
            onStepEv: (double delta) =>
                ctrl.setExposureEv(telemetry.exposureEv + delta),
            onResetEv: () => ctrl.setExposureEv(0),
            onToggleTorch: ctrl.toggleTorch,
            onToggleOledBlackout: ctrl.toggleOledBlackout,
          ),
          const SizedBox(height: LensBridgeSpacing.lg),
          _ContinuityEffectsSection(
            effects: effects,
            onEffectsChanged: (VideoEffectsConfig next) =>
                unawaited(ctrl.updateEffects(next)),
          ),
        ],
      ),
    );
  }
}

class _HardwareControlsCard extends StatelessWidget {
  const _HardwareControlsCard({
    required this.telemetry,
    required this.onSelectLens,
    required this.onStepEv,
    required this.onResetEv,
    required this.onToggleTorch,
    required this.onToggleOledBlackout,
  });

  final TelemetrySnapshot telemetry;
  final ValueChanged<CameraLensInfo> onSelectLens;
  final ValueChanged<double> onStepEv;
  final VoidCallback onResetEv;
  final VoidCallback onToggleTorch;
  final VoidCallback onToggleOledBlackout;

  @override
  Widget build(BuildContext context) {
    final evSign = telemetry.exposureEv >= 0 ? '+' : '';
    final evText = '$evSign${telemetry.exposureEv.toStringAsFixed(1)} EV';

    return HairlineSectionCard(
      title: 'Optical Lenses & Phone Hardware',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          OpticalLensSelector(
            lenses: CameraLensInfo.standardPresets,
            activeZoomRatio: telemetry.activeZoomRatio,
            onSelectLens: onSelectLens,
          ),
          const SizedBox(height: LensBridgeSpacing.lg),
          Wrap(
            spacing: LensBridgeSpacing.sm,
            runSpacing: LensBridgeSpacing.sm,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              _AccessibleHardwareButton(
                icon: Icons.remove_rounded,
                label: '-0.5 EV',
                semanticLabel: 'Decrease camera exposure by 0.5 EV',
                onTap: () => onStepEv(-0.5),
              ),
              _AccessibleHardwareButton(
                icon: Icons.exposure_rounded,
                label: evText,
                semanticLabel: 'Reset exposure compensation, current $evText',
                onTap: onResetEv,
              ),
              _AccessibleHardwareButton(
                icon: Icons.add_rounded,
                label: '+0.5 EV',
                semanticLabel: 'Increase camera exposure by 0.5 EV',
                onTap: () => onStepEv(0.5),
              ),
              _AccessibleHardwareButton(
                icon: telemetry.torchEnabled
                    ? Icons.flashlight_on_rounded
                    : Icons.flashlight_off_rounded,
                label: telemetry.torchEnabled ? 'Torch On' : 'Torch Off',
                semanticLabel: 'Toggle rear LED flash torch',
                active: telemetry.torchEnabled,
                onTap: onToggleTorch,
              ),
              _AccessibleHardwareButton(
                icon: Icons.nightlight_round,
                label: telemetry.oledBlackoutEnabled
                    ? 'OLED Dock Active'
                    : 'OLED Blackout',
                semanticLabel: 'Toggle Android OLED Blackout saver screen',
                active: telemetry.oledBlackoutEnabled,
                onTap: onToggleOledBlackout,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _AccessibleHardwareButton extends StatelessWidget {
  const _AccessibleHardwareButton({
    required this.icon,
    required this.label,
    required this.semanticLabel,
    required this.onTap,
    this.active = false,
  });

  final IconData icon;
  final String label;
  final String semanticLabel;
  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bg = active ? scheme.primary : Colors.transparent;
    final fg = active ? scheme.onPrimary : scheme.onSurface;

    return Semantics(
      button: true,
      toggled: active,
      label: semanticLabel,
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
            constraints: const BoxConstraints(minWidth: 52, minHeight: 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: LensBridgeSpacing.md,
                vertical: LensBridgeSpacing.sm,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(icon, size: 18, color: fg),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      label,
                      style: LensBridgeTheme.tabularMetricStyle(
                        Theme.of(context).textTheme.labelLarge,
                      ).copyWith(color: fg, fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ContinuityEffectsSection extends StatelessWidget {
  const _ContinuityEffectsSection({
    required this.effects,
    required this.onEffectsChanged,
  });

  final VideoEffectsConfig effects;
  final ValueChanged<VideoEffectsConfig> onEffectsChanged;

  @override
  Widget build(BuildContext context) {
    return HairlineSectionCard(
      title: 'Apple Silicon Continuity Effects (ANE & Metal)',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          ContinuityEffectTile(
            icon: Icons.portrait_rounded,
            title: 'Portrait Bokeh',
            subtitle: 'Vision Neural Engine person segmentation & depth blur',
            enabled: effects.portraitBokeh,
            onChanged: (bool v) =>
                onEffectsChanged(effects.copyWith(portraitBokeh: v)),
          ),
          const SizedBox(height: LensBridgeSpacing.sm),
          ContinuityEffectTile(
            icon: Icons.wb_incandescent_outlined,
            title: 'Studio Light',
            subtitle: 'Illuminates facial contours and dims background clutter',
            enabled: effects.studioLight,
            onChanged: (bool v) =>
                onEffectsChanged(effects.copyWith(studioLight: v)),
          ),
          const SizedBox(height: LensBridgeSpacing.sm),
          ContinuityEffectTile(
            icon: Icons.center_focus_strong_rounded,
            title: 'Center Stage',
            subtitle: '15 Hz face tracking with critically damped framing',
            enabled: effects.centerStage,
            onChanged: (bool v) =>
                onEffectsChanged(effects.copyWith(centerStage: v)),
          ),
          const SizedBox(height: LensBridgeSpacing.sm),
          ContinuityEffectTile(
            icon: Icons.table_restaurant_outlined,
            title: 'Desk View (0.5x)',
            subtitle: 'Ultra-wide perspective homography warp of your desk',
            enabled: effects.deskView,
            onChanged: (bool v) =>
                onEffectsChanged(effects.copyWith(deskView: v)),
          ),
          const SizedBox(height: LensBridgeSpacing.sm),
          ContinuityEffectTile(
            icon: Icons.hd_outlined,
            title: '4K Super-Resolution',
            subtitle: 'VT Low-Latency Scaler + MetalFX 1080p to 4K upscale',
            enabled: effects.superResolution4k,
            onChanged: (bool v) =>
                onEffectsChanged(effects.copyWith(superResolution4k: v)),
          ),
          const SizedBox(height: LensBridgeSpacing.sm),
          ContinuityEffectTile(
            icon: Icons.flip_rounded,
            title: 'Mirror Video',
            subtitle: 'Horizontal selfie flip across preview and virtual cam',
            enabled: effects.mirrorHorizontal,
            onChanged: (bool v) =>
                onEffectsChanged(effects.copyWith(mirrorHorizontal: v)),
          ),
        ],
      ),
    );
  }
}
