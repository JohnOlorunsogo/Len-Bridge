import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

import '../../state/android_camera_providers.dart';

/// Primary Android Continuity Camera viewfinder screen with zero-copy preview,
/// optical lens selection, connection health, and 1-tap OLED Blackout Dock.
class AndroidViewfinderScreen extends ConsumerWidget {
  /// Creates an [AndroidViewfinderScreen].
  const AndroidViewfinderScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final devStatus = ref.watch(
      androidCameraProvider.select((AndroidCompanionState s) => s.deviceStatus),
    );
    final lenses = ref.watch(
      androidCameraProvider.select((AndroidCompanionState s) => s.lenses),
    );
    final telemetry = ref.watch(
      androidCameraProvider.select((AndroidCompanionState s) => s.telemetry),
    );
    final pinnedMac = ref.watch(
      androidCameraProvider.select((AndroidCompanionState s) => s.pinnedMac),
    );
    final banner = ref.watch(
      androidCameraProvider.select(
        (AndroidCompanionState s) => s.statusMessage,
      ),
    );
    final ctrl = ref.read(androidCameraProvider.notifier);

    return Scaffold(
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(LensBridgeSpacing.lg),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _TopAppHeader(
                deviceModel: devStatus.deviceModel,
                pinnedMacName: pinnedMac?.name ?? telemetry.pairedDeviceName,
                phase: telemetry.phase,
                stationaryMounted: devStatus.stationaryMounted,
                canReconnect: pinnedMac != null && !telemetry.phase.isStreaming,
                onReconnect: () =>
                    unawaited(ctrl.reconnectPinnedMac(userInitiated: true)),
                onOpenPair: () => context.go('/pair'),
                onOpenSetup: () => context.go('/setup'),
              ),
              if (banner != null && banner.isNotEmpty) ...<Widget>[
                const SizedBox(height: LensBridgeSpacing.md),
                _FeedbackBanner(message: banner),
              ],
              const SizedBox(height: LensBridgeSpacing.lg),
              _ZeroCopyViewfinderCard(
                textureId: devStatus.previewTextureId,
                telemetry: telemetry,
              ),
              const SizedBox(height: LensBridgeSpacing.lg),
              HairlineSectionCard(
                title: 'Continuity Stream Health',
                child: TelemetryPillStrip(snapshot: telemetry),
              ),
              const SizedBox(height: LensBridgeSpacing.lg),
              HairlineSectionCard(
                title: 'Optical Camera Lenses & Torch',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    OpticalLensSelector(
                      lenses: lenses,
                      activeZoomRatio: telemetry.activeZoomRatio,
                      onSelectLens: (CameraLensInfo l) =>
                          unawaited(ctrl.selectLens(l)),
                    ),
                    const SizedBox(height: LensBridgeSpacing.md),
                    Wrap(
                      spacing: LensBridgeSpacing.sm,
                      runSpacing: LensBridgeSpacing.sm,
                      children: <Widget>[
                        _PhoneActionButton(
                          icon: telemetry.torchEnabled
                              ? Icons.flashlight_on_rounded
                              : Icons.flashlight_off_rounded,
                          label: telemetry.torchEnabled
                              ? 'Torch On'
                              : 'Torch Off',
                          active: telemetry.torchEnabled,
                          onTap: () => unawaited(ctrl.toggleTorch()),
                        ),
                        _PhoneActionButton(
                          icon: Icons.nightlight_round,
                          label: 'OLED Blackout Dock',
                          primary: true,
                          onTap: () {
                            unawaited(ctrl.setOledBlackout(enabled: true));
                            context.go('/blackout');
                          },
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TopAppHeader extends StatelessWidget {
  const _TopAppHeader({
    required this.deviceModel,
    required this.pinnedMacName,
    required this.phase,
    required this.stationaryMounted,
    required this.canReconnect,
    required this.onReconnect,
    required this.onOpenPair,
    required this.onOpenSetup,
  });

  final String deviceModel;
  final String? pinnedMacName;
  final ContinuityPhase phase;
  final bool stationaryMounted;
  final bool canReconnect;
  final VoidCallback onReconnect;
  final VoidCallback onOpenPair;
  final VoidCallback onOpenSetup;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hostSummary = switch ((pinnedMacName, phase)) {
      (final String name, ContinuityPhase.streamingUsb) ||
      (final String name, ContinuityPhase.streamingWifi) ||
      (
        final String name,
        ContinuityPhase.failoverHandover,
      ) => 'Live with $name',
      (final String name, ContinuityPhase.armed) =>
        'Connected to $name (Standby)',
      (final String name, _) => 'Linked to $name (Disconnected)',
      (null, _) => 'Not paired with a Mac yet',
    };
    final mountBadge = stationaryMounted ? ' · Lid Mounted' : '';

    return Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: LensBridgeSpacing.sm,
      runSpacing: LensBridgeSpacing.sm,
      children: <Widget>[
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              'LensBridge',
              style: theme.textTheme.titleLarge?.copyWith(
                fontWeight: FontWeight.w800,
              ),
            ),
            Text(
              '$deviceModel · $hostSummary$mountBadge',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
        Wrap(
          spacing: LensBridgeSpacing.sm,
          runSpacing: LensBridgeSpacing.sm,
          children: <Widget>[
            if (canReconnect)
              _PhoneActionButton(
                icon: Icons.link_rounded,
                label: 'Reconnect',
                primary: true,
                onTap: onReconnect,
              ),
            _PhoneActionButton(
              icon: Icons.qr_code_scanner_rounded,
              label: 'Pair Mac',
              onTap: onOpenPair,
            ),
            _PhoneActionButton(
              icon: Icons.tune_rounded,
              label: 'Setup',
              onTap: onOpenSetup,
            ),
          ],
        ),
      ],
    );
  }
}

class _ZeroCopyViewfinderCard extends StatelessWidget {
  const _ZeroCopyViewfinderCard({
    required this.textureId,
    required this.telemetry,
  });

  final int textureId;
  final TelemetrySnapshot telemetry;

  @override
  Widget build(BuildContext context) {
    final hasSurface = textureId >= 0 && telemetry.phase.isStreaming;
    final resLabel =
        '${telemetry.requestedWidth}x${telemetry.requestedHeight}'
        '@${telemetry.requestedFps}';

    return HairlineSectionCard(
      title: 'Camera2 Hardware HEVC Viewfinder',
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 220),
          child: AspectRatio(
            aspectRatio: 16 / 9,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: hasSurface
                  ? Texture(textureId: textureId)
                  : DecoratedBox(
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          colors: <Color>[Color(0xFF0F172A), Color(0xFF1E293B)],
                        ),
                      ),
                      child: Center(
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.all(LensBridgeSpacing.md),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              const Icon(
                                Icons.camera_outdoor_outlined,
                                color: Color(0xFFF8FAFC),
                                size: 32,
                              ),
                              const SizedBox(height: LensBridgeSpacing.xs),
                              Text(
                                telemetry.phase.isStreaming
                                    ? 'Zero-Copy Surface Active ($resLabel)'
                                    : 'Armed Standby (0 W Camera Drain)',
                                textAlign: TextAlign.center,
                                style: Theme.of(context).textTheme.bodyMedium
                                    ?.copyWith(
                                      color: const Color(0xFFF8FAFC),
                                      fontWeight: FontWeight.w600,
                                    ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

class _FeedbackBanner extends StatelessWidget {
  const _FeedbackBanner({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.primaryContainer,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.primary),
      ),
      child: Padding(
        padding: const EdgeInsets.all(LensBridgeSpacing.md),
        child: Text(
          message,
          style: Theme.of(context).textTheme.bodyMedium?.copyWith(
            color: scheme.onPrimaryContainer,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

class _PhoneActionButton extends StatelessWidget {
  const _PhoneActionButton({
    required this.icon,
    required this.label,
    required this.onTap,
    this.primary = false,
    this.active = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool primary;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final highlighted = primary || active;
    final bg = highlighted ? scheme.primary : Colors.transparent;
    final fg = highlighted ? scheme.onPrimary : scheme.onSurface;

    return Semantics(
      button: true,
      toggled: active,
      label: label,
      excludeSemantics: true,
      child: Material(
        color: bg,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(
            color: highlighted ? scheme.primary : scheme.outline,
          ),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 56, minHeight: 48),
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
                      style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: fg,
                        fontWeight: FontWeight.w700,
                      ),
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
