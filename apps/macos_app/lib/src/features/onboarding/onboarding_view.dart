import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

import '../../state/macos_studio_providers.dart';

/// Guided setup screen for the video-first `CMIOExtension` Camera Extension
/// and optional 1-click `LensBridgeAudio.driver` CoreAudio Virtual Microphone.
class OnboardingView extends ConsumerWidget {
  /// Creates an [OnboardingView].
  const OnboardingView({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final integration = ref.watch(
      macStudioProvider.select((MacStudioState s) => s.integrationStatus),
    );
    final banner = ref.watch(
      macStudioProvider.select((MacStudioState s) => s.statusBanner),
    );
    final ctrl = ref.read(macStudioProvider.notifier);
    final theme = Theme.of(context);

    return SingleChildScrollView(
      padding: const EdgeInsets.all(LensBridgeSpacing.xl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (banner != null && banner.isNotEmpty) ...<Widget>[
            _StatusNoticeCard(message: banner),
            const SizedBox(height: LensBridgeSpacing.lg),
          ],
          HairlineSectionCard(
            title: '1. LensBridge Camera System Extension (CMIOExtension)',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  'Status: ${integration.extensionStatusLabel}',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: LensBridgeSpacing.sm),
                Text(
                  'Exposes "LensBridge Camera" natively to Zoom, FaceTime, '
                  'Google Meet, OBS, and QuickTime via zero-copy IOSurface '
                  'buffers signed under Team A94Y64M4JL.',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: LensBridgeSpacing.lg),
                Wrap(
                  spacing: LensBridgeSpacing.sm,
                  runSpacing: LensBridgeSpacing.sm,
                  children: <Widget>[
                    _OnboardingActionButton(
                      icon: Icons.verified_user_outlined,
                      label: integration.isCameraExtensionActive
                          ? 'Re-Verify Extension'
                          : 'Activate Camera Extension',
                      primary: !integration.isCameraExtensionActive,
                      onTap: () => unawaited(ctrl.activateCameraExtension()),
                    ),
                    _OnboardingActionButton(
                      icon: Icons.settings_outlined,
                      label: 'Open System Settings',
                      onTap: () => unawaited(ctrl.openExtensionSettings()),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: LensBridgeSpacing.lg),
          HairlineSectionCard(
            title: '2. Optional Linked Virtual Microphone (CoreAudio HAL)',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  integration.virtualMicInstalled
                      ? 'Status: Installed (/Library/Audio/Plug-Ins/HAL/)'
                      : 'Status: Optional — Video works immediately without it',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: LensBridgeSpacing.sm),
                Text(
                  'Installs LensBridgeAudio.driver linked via '
                  'DeviceLinkedCoreAudioDeviceUID for zero-drift 48 kHz Opus '
                  'microphone audio and Zoom/Meet echo cancellation.',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: LensBridgeSpacing.lg),
                _OnboardingActionButton(
                  icon: Icons.mic_none_rounded,
                  label: integration.virtualMicInstalled
                      ? 'Reinstall Virtual Microphone'
                      : '1-Click Install Virtual Microphone',
                  primary: !integration.virtualMicInstalled,
                  onTap: () => unawaited(ctrl.installVirtualMicrophone()),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _StatusNoticeCard extends StatelessWidget {
  const _StatusNoticeCard({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.primaryContainer,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: scheme.primary),
      ),
      child: Padding(
        padding: const EdgeInsets.all(LensBridgeSpacing.md),
        child: Row(
          children: <Widget>[
            Icon(Icons.info_outline_rounded, color: scheme.onPrimaryContainer),
            const SizedBox(width: LensBridgeSpacing.md),
            Expanded(
              child: Text(
                message,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: scheme.onPrimaryContainer,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _OnboardingActionButton extends StatelessWidget {
  const _OnboardingActionButton({
    required this.icon,
    required this.label,
    required this.onTap,
    this.primary = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bg = primary ? scheme.primary : Colors.transparent;
    final fg = primary ? scheme.onPrimary : scheme.onSurface;

    return Semantics(
      button: true,
      label: label,
      excludeSemantics: true,
      child: Material(
        color: bg,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: primary ? scheme.primary : scheme.outline),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 64, minHeight: 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: LensBridgeSpacing.lg,
                vertical: LensBridgeSpacing.sm,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(icon, size: 18, color: fg),
                  const SizedBox(width: LensBridgeSpacing.sm),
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
