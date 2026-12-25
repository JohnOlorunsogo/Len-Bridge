import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

import '../../state/macos_studio_providers.dart';

/// Two setup steps: the camera extension, then the optional microphone.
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
    final cameraOn = integration.isCameraExtensionActive;
    final micOn = integration.virtualMicInstalled;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(LensBridgeSpacing.xl),
      child: Align(
        alignment: Alignment.topLeft,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Semantics(
                header: true,
                child: Text(
                  'Set up this Mac',
                  style: Theme.of(context).textTheme.headlineMedium,
                ),
              ),
              const SizedBox(height: LensBridgeSpacing.sm),
              Text(
                'Video apps see your phone as a camera called LensBridge '
                'Camera once step 1 is done.',
                style: Theme.of(context).textTheme.bodyLarge,
              ),
              const SizedBox(height: LensBridgeSpacing.xl),
              if (banner != null && banner.isNotEmpty) ...<Widget>[
                StatusNotice(message: banner),
                const SizedBox(height: LensBridgeSpacing.lg),
              ],
              _Step(
                number: 1,
                done: cameraOn,
                title: 'Turn on LensBridge Camera',
                status: integration.extensionStatusLabel,
                body:
                    'Adds LensBridge Camera to Zoom, FaceTime, Google Meet, '
                    'OBS and QuickTime. macOS asks you to allow it in System '
                    'Settings.',
                actions: <Widget>[
                  if (cameraOn)
                    OutlinedButton(
                      onPressed: () =>
                          unawaited(ctrl.activateCameraExtension()),
                      child: const Text('Check again'),
                    )
                  else
                    FilledButton(
                      onPressed: () =>
                          unawaited(ctrl.activateCameraExtension()),
                      child: const Text('Turn on camera'),
                    ),
                  TextButton(
                    onPressed: () => unawaited(ctrl.openExtensionSettings()),
                    child: const Text('Open System Settings'),
                  ),
                ],
              ),
              const SizedBox(height: LensBridgeSpacing.lg),
              _Step(
                number: 2,
                done: micOn,
                title: 'Add the LensBridge microphone',
                status: micOn
                    ? 'Installed'
                    : 'Optional. Video works without it',
                body:
                    "Sends the phone's microphone to video apps, in sync "
                    'with the picture. Needs your administrator password.',
                actions: <Widget>[
                  if (micOn)
                    OutlinedButton(
                      onPressed: () =>
                          unawaited(ctrl.installVirtualMicrophone()),
                      child: const Text('Reinstall microphone'),
                    )
                  else
                    FilledButton(
                      onPressed: () =>
                          unawaited(ctrl.installVirtualMicrophone()),
                      child: const Text('Install microphone'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Step extends StatelessWidget {
  const _Step({
    required this.number,
    required this.done,
    required this.title,
    required this.status,
    required this.body,
    required this.actions,
  });

  final int number;
  final bool done;
  final String title;
  final String status;
  final String body;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final tokens = LensBridgeTokens.of(context);

    return HairlineSectionCard(
      padding: const EdgeInsets.all(LensBridgeSpacing.xl),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Semantics(
            label: done ? 'Step $number, done' : 'Step $number, to do',
            excludeSemantics: true,
            child: Container(
              width: 36,
              height: 36,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: done ? tokens.healthy : Colors.transparent,
                border: done ? null : Border.all(color: scheme.outline),
              ),
              child: done
                  ? Icon(Icons.check_rounded, size: 20, color: scheme.surface)
                  : Text(
                      '$number',
                      style: LensBridgeTheme.tabularMetricStyle(
                        theme.textTheme.titleSmall,
                      ),
                    ),
            ),
          ),
          const SizedBox(width: LensBridgeSpacing.lg),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(title, style: theme.textTheme.titleLarge),
                const SizedBox(height: LensBridgeSpacing.xs),
                Text(
                  status,
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: done ? tokens.healthy : scheme.onSurface,
                  ),
                ),
                const SizedBox(height: LensBridgeSpacing.sm),
                Text(
                  body,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: LensBridgeSpacing.lg),
                Wrap(
                  spacing: LensBridgeSpacing.sm,
                  runSpacing: LensBridgeSpacing.sm,
                  children: actions,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
