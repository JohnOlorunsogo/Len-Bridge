import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

import '../../state/android_camera_providers.dart';
import 'widgets/capture_controls.dart';
import 'widgets/connection_header.dart';
import 'widgets/phone_viewfinder.dart';

/// The phone's home screen: link status, viewfinder, stream readouts and the
/// camera controls. Side by side when the phone is held landscape.
class AndroidViewfinderScreen extends ConsumerWidget {
  /// Creates an [AndroidViewfinderScreen].
  const AndroidViewfinderScreen({super.key});

  /// Width at which the viewfinder and controls sit side by side.
  static const double wideBreakpoint = 720;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(androidCameraProvider);
    final ctrl = ref.read(androidCameraProvider.notifier);
    final telemetry = s.telemetry;
    final pinnedMac = s.pinnedMac;

    final header = ConnectionHeader(
      deviceModel: s.deviceStatus.deviceModel,
      macName: pinnedMac?.name ?? telemetry.pairedDeviceName,
      phase: telemetry.phase,
      mounted: s.deviceStatus.stationaryMounted,
      canReconnect: pinnedMac != null && !telemetry.phase.isStreaming,
      reconnecting: s.pairingBusy,
      onReconnect: () =>
          unawaited(ctrl.reconnectPinnedMac(userInitiated: true)),
      onOpenPair: () => context.go('/pair'),
      onOpenSetup: () => context.go('/setup'),
    );
    // Successes already show in the header; only problems get a notice here.
    final banner = s.statusMessage;
    final notice = banner == null || banner.isEmpty || !s.statusIsProblem
        ? null
        : StatusNotice(message: banner, tone: StatusTone.warning);
    final viewfinder = PhoneViewfinder(
      textureId: s.deviceStatus.previewTextureId,
      telemetry: telemetry,
      orientation: s.captureOrientation,
    );
    final readouts = telemetry.phase == ContinuityPhase.idle
        ? null
        : HairlineSectionCard(
            title: 'Stream',
            child: TelemetryPillStrip(snapshot: telemetry),
          );
    final pairPrompt = pinnedMac == null && telemetry.pairedDeviceName == null
        ? _PairPrompt(onPair: () => context.go('/pair'))
        : null;
    final controls = CaptureControls(
      lenses: s.lenses,
      telemetry: telemetry,
      orientation: s.captureOrientation,
      onSelectLens: (CameraLensInfo l) => unawaited(ctrl.selectLens(l)),
      onSelectLock: (CaptureOrientationLock l) =>
          unawaited(ctrl.setOrientationLock(l)),
      onRotate: () => unawaited(ctrl.rotateCaptureClockwise()),
      onToggleTorch: () => unawaited(ctrl.toggleTorch()),
      onBlackout: () {
        unawaited(ctrl.setOledBlackout(enabled: true));
        context.go('/blackout');
      },
    );

    const gap = SizedBox(height: LensBridgeSpacing.md);
    return Scaffold(
      body: SafeArea(
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            if (constraints.maxWidth < wideBreakpoint) {
              return ListView(
                padding: const EdgeInsets.all(LensBridgeSpacing.lg),
                children: <Widget>[
                  header,
                  if (notice != null) ...<Widget>[gap, notice],
                  const SizedBox(height: LensBridgeSpacing.lg),
                  viewfinder,
                  gap,
                  if (pairPrompt != null) ...<Widget>[pairPrompt, gap],
                  if (readouts != null) ...<Widget>[readouts, gap],
                  controls,
                ],
              );
            }
            return Padding(
              padding: const EdgeInsets.all(LensBridgeSpacing.lg),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Expanded(
                    child: ListView(
                      children: <Widget>[
                        header,
                        if (notice != null) ...<Widget>[gap, notice],
                        gap,
                        // Keep the whole picture on screen beside the controls.
                        ConstrainedBox(
                          constraints: BoxConstraints(
                            maxHeight: constraints.maxHeight - 160,
                          ),
                          child: Center(child: viewfinder),
                        ),
                        if (readouts != null) ...<Widget>[gap, readouts],
                      ],
                    ),
                  ),
                  const SizedBox(width: LensBridgeSpacing.lg),
                  SizedBox(
                    width: 360,
                    child: ListView(
                      children: <Widget>[
                        if (pairPrompt != null) ...<Widget>[pairPrompt, gap],
                        controls,
                      ],
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

class _PairPrompt extends StatelessWidget {
  const _PairPrompt({required this.onPair});

  final VoidCallback onPair;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return HairlineSectionCard(
      child: Row(
        children: <Widget>[
          const BrandIllustration(BrandIllustrationKind.pairing, width: 96),
          const SizedBox(width: LensBridgeSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text('Pair with your Mac', style: theme.textTheme.titleMedium),
                const SizedBox(height: LensBridgeSpacing.xs),
                Text(
                  'Scan the code in LensBridge on your Mac. You only do '
                  'this once.',
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: LensBridgeSpacing.sm),
                FilledButton(onPressed: onPair, child: const Text('Scan code')),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
