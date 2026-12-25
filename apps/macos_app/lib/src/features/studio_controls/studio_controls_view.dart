import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

import '../../state/macos_studio_providers.dart';
import 'live_preview_card.dart';
import 'preview_demand_scope.dart';
import 'studio_side_panel.dart';

/// The Camera page: preview and readouts beside the phone and effect
/// controls, stacked in one column when the window is narrow.
class StudioControlsView extends ConsumerWidget {
  /// Creates a [StudioControlsView].
  const StudioControlsView({this.compact = false, super.key});

  /// Single tight column for the compact window.
  final bool compact;

  /// Content width at which controls move beside the preview.
  static const double twoColumnBreakpoint = 980;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(macStudioProvider);
    final ctrl = ref.read(macStudioProvider.notifier);
    final telemetry = s.telemetry;
    final integration = s.integrationStatus;

    final notice = integration.isCameraExtensionActive
        ? null
        : StatusNotice(
            tone: StatusTone.warning,
            title: 'Virtual camera is off',
            message:
                "Video apps can't see LensBridge Camera yet. "
                '${integration.extensionStatusLabel}.',
            action: FilledButton(
              onPressed: () => context.go('/onboarding'),
              child: const Text('Set up camera'),
            ),
          );
    final preview = PreviewDemandScope(
      child: LivePreviewCard(
        textureId: s.previewTextureId,
        telemetry: telemetry,
        diagnosticActive: s.diagnosticFeedEnabled,
        showDeskViewGuides: s.effects.deskView,
        onToggleDiagnostic: () => unawaited(ctrl.toggleDiagnosticPattern()),
      ),
    );
    final readouts = HairlineSectionCard(
      title: 'Stream',
      child: TelemetryPillStrip(snapshot: telemetry, showReceivedFps: true),
    );
    final phoneControls = PhoneControlsPanel(
      telemetry: telemetry,
      lenses: s.lenses,
      onSelectLens: ctrl.selectOpticalLens,
      onStepEv: (double delta) =>
          ctrl.setExposureEv(telemetry.exposureEv + delta),
      onResetEv: () => ctrl.setExposureEv(0),
      onToggleTorch: ctrl.toggleTorch,
      onToggleOledBlackout: ctrl.toggleOledBlackout,
    );
    final effects = EffectsPanel(
      effects: s.effects,
      onEffectsChanged: (VideoEffectsConfig next) =>
          unawaited(ctrl.updateEffects(next)),
    );

    const gap = SizedBox(height: LensBridgeSpacing.lg);
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final padding = EdgeInsets.all(
          compact ? LensBridgeSpacing.md : LensBridgeSpacing.xl,
        );
        if (compact || constraints.maxWidth < twoColumnBreakpoint) {
          // Not a lazy ListView: the preview must stay mounted while the
          // page scrolls, or the phone drops to standby (PreviewDemandScope).
          return SingleChildScrollView(
            padding: padding,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                if (notice != null) ...<Widget>[notice, gap],
                preview,
                gap,
                readouts,
                gap,
                phoneControls,
                gap,
                effects,
              ],
            ),
          );
        }
        return SingleChildScrollView(
          padding: padding,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (notice != null) ...<Widget>[notice, gap],
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[preview, gap, readouts, gap, effects],
                    ),
                  ),
                  const SizedBox(width: LensBridgeSpacing.lg),
                  SizedBox(width: 360, child: phoneControls),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}
