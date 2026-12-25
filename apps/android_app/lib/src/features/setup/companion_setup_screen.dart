import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

import '../../state/android_camera_providers.dart';
import '../../widgets/screen_header.dart';

/// Three steps that keep the phone ready to stream while it sits on a mount.
class CompanionSetupScreen extends ConsumerWidget {
  /// Creates a [CompanionSetupScreen].
  const CompanionSetupScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final status = ref.watch(
      androidCameraProvider.select((AndroidCompanionState s) => s.deviceStatus),
    );
    final ctrl = ref.read(androidCameraProvider.notifier);

    final batteryGuide = status.isXiaomiOrRedmi
        ? 'On Xiaomi / Redmi HyperOS, set Battery saver to No restrictions '
              'and turn on Autostart.'
        : status.isSamsung
        ? 'On Samsung One UI, set App info › Battery to Unrestricted.'
        : 'Set LensBridge’s battery use to Unrestricted in App info.';

    return Scaffold(
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: ListView(
              padding: const EdgeInsets.all(LensBridgeSpacing.lg),
              children: <Widget>[
                ScreenHeader(
                  title: 'Phone setup',
                  onBack: () => context.go('/'),
                ),
                const SizedBox(height: LensBridgeSpacing.md),
                Text(
                  'Do these once so the phone is ready whenever your Mac '
                  'needs the camera.',
                  style: Theme.of(context).textTheme.bodyLarge,
                ),
                const SizedBox(height: LensBridgeSpacing.lg),
                _SetupStep(
                  number: 1,
                  done: status.hasCameraPermission && status.hasMicPermission,
                  title: 'Allow camera and microphone',
                  body:
                      'LensBridge needs both to send video and sound to '
                      'your Mac.',
                  actionLabel: 'Allow access',
                  onAction: () => unawaited(ctrl.requestPermissions()),
                ),
                const SizedBox(height: LensBridgeSpacing.md),
                _SetupStep(
                  number: 2,
                  done: status.ignoringBatteryOptimizations,
                  title: 'Let it run in the background',
                  body:
                      '$batteryGuide Otherwise the phone may stop '
                      'listening for your Mac.',
                  actionLabel: 'Open battery settings',
                  onAction: () => unawaited(ctrl.openBatterySettings()),
                ),
                const SizedBox(height: LensBridgeSpacing.md),
                _SetupStep(
                  number: 3,
                  done: status.canUseFullScreenIntent,
                  title: 'Wake from the lock screen',
                  body:
                      'Lets the camera start when a call begins on your '
                      'Mac, even if the phone is locked.',
                  actionLabel: 'Allow full-screen wake',
                  onAction: () => unawaited(ctrl.openFullScreenWakeSettings()),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SetupStep extends StatelessWidget {
  const _SetupStep({
    required this.number,
    required this.done,
    required this.title,
    required this.body,
    required this.actionLabel,
    required this.onAction,
  });

  final int number;
  final bool done;
  final String title;
  final String body;
  final String actionLabel;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final tokens = LensBridgeTokens.of(context);

    return HairlineSectionCard(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Semantics(
            label: done ? 'Step $number, done' : 'Step $number, to do',
            excludeSemantics: true,
            child: Container(
              width: 32,
              height: 32,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: done ? tokens.healthy : Colors.transparent,
                border: done ? null : Border.all(color: scheme.outline),
              ),
              child: done
                  ? Icon(Icons.check_rounded, size: 18, color: scheme.surface)
                  : Text(
                      '$number',
                      style: LensBridgeTheme.tabularMetricStyle(
                        theme.textTheme.labelLarge,
                      ),
                    ),
            ),
          ),
          const SizedBox(width: LensBridgeSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(title, style: theme.textTheme.titleMedium),
                const SizedBox(height: LensBridgeSpacing.xs),
                Text(
                  body,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: LensBridgeSpacing.md),
                if (done)
                  Text('Done', style: theme.textTheme.labelLarge)
                else
                  OutlinedButton(onPressed: onAction, child: Text(actionLabel)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
