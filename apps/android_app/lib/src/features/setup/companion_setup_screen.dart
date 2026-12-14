import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

import '../../state/android_camera_providers.dart';

/// Guided Continuity readiness checklist tailored for Samsung One UI and
/// Xiaomi/Redmi HyperOS background power & Android 14–16+ wake rules.
class CompanionSetupScreen extends ConsumerWidget {
  /// Creates a [CompanionSetupScreen].
  const CompanionSetupScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final status = ref.watch(
      androidCameraProvider.select((AndroidCompanionState s) => s.deviceStatus),
    );
    final ctrl = ref.read(androidCameraProvider.notifier);
    final theme = Theme.of(context);

    final oemBatteryGuide = status.isXiaomiOrRedmi
        ? 'Xiaomi / Redmi HyperOS: Set Battery Saver to "No Restrictions" and '
              'enable Autostart so BLE lid-mount standby stays armed.'
        : 'Samsung One UI: Set App Info -> Battery to "Unrestricted" so 60fps '
              'OLED Blackout sessions never throttle Wi-Fi.';

    return Scaffold(
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(LensBridgeSpacing.lg),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: LensBridgeSpacing.sm,
                runSpacing: LensBridgeSpacing.sm,
                children: <Widget>[
                  Text(
                    'Continuity Readiness',
                    style: theme.textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  _SetupActionButton(
                    icon: Icons.arrow_back_rounded,
                    label: 'Back',
                    onTap: () => context.go('/'),
                  ),
                ],
              ),
              const SizedBox(height: LensBridgeSpacing.lg),
              HairlineSectionCard(
                title: '1. Camera, 48 kHz Microphone & BLE Permissions',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      status.hasCameraPermission && status.hasMicPermission
                          ? 'Granted — Camera2 & 48 kHz Opus audio ready'
                          : 'Required — Grant Camera & Microphone access',
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: LensBridgeSpacing.md),
                    _SetupActionButton(
                      icon: Icons.security_rounded,
                      label: 'Grant Media Permissions',
                      onTap: () => unawaited(ctrl.requestPermissions()),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: LensBridgeSpacing.lg),
              HairlineSectionCard(
                title: '2. Samsung One UI & Redmi HyperOS Battery Policy',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      oemBatteryGuide,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: LensBridgeSpacing.md),
                    _SetupActionButton(
                      icon: Icons.battery_saver_rounded,
                      label: status.ignoringBatteryOptimizations
                          ? 'Unrestricted Battery Enabled'
                          : 'Open Battery Settings',
                      onTap: () => unawaited(ctrl.openBatterySettings()),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: LensBridgeSpacing.lg),
              HairlineSectionCard(
                title: '3. Android 14+ Instant Lid-Mount Wake',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      'Allows macOS Zoom/FaceTime demand to present an instant '
                      'wake card when your phone is locked on a MacBook mount.',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: LensBridgeSpacing.md),
                    _SetupActionButton(
                      icon: Icons.notifications_active_outlined,
                      label: status.canUseFullScreenIntent
                          ? 'Full-Screen Wake Ready'
                          : 'Allow Full-Screen Wake',
                      onTap: () => unawaited(ctrl.openFullScreenWakeSettings()),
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

class _SetupActionButton extends StatelessWidget {
  const _SetupActionButton({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: label,
      excludeSemantics: true,
      child: Material(
        color: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: scheme.outline),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 56, minHeight: 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: LensBridgeSpacing.lg,
                vertical: LensBridgeSpacing.sm,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(icon, size: 18, color: scheme.onSurface),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      label,
                      style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: scheme.onSurface,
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
