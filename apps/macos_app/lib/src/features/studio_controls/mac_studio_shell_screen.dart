import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

import '../../state/macos_studio_providers.dart';
import '../desk_view/desk_view_calibrator_view.dart';
import '../diagnostics/diagnostics_view.dart';
import '../onboarding/onboarding_view.dart';
import '../pairing/pairing_view.dart';
import 'studio_controls_view.dart';

/// Top-level sections of the Mac app.
enum MacStudioSection {
  /// Live preview, lens and effects.
  studio('/', 'Camera', Icons.videocam_outlined),

  /// QR pairing and USB phones.
  pairing('/pairing', 'Pair phone', Icons.qr_code_2_rounded),

  /// Desk View tilt calibration.
  deskView('/desk-view', 'Desk View', Icons.table_restaurant_outlined),

  /// Camera extension and microphone setup.
  onboarding('/onboarding', 'Setup', Icons.task_alt_rounded),

  /// Stream and CoreMediaIO internals.
  diagnostics('/diagnostics', 'Diagnostics', Icons.monitor_heart_outlined);

  const MacStudioSection(this.route, this.label, this.icon);

  /// `go_router` path.
  final String route;

  /// Navigation label.
  final String label;

  /// Navigation icon.
  final IconData icon;
}

/// The Mac window: a sidebar at desktop widths (`>= 760`), a top bar below.
class MacStudioShellScreen extends ConsumerWidget {
  /// Creates a [MacStudioShellScreen].
  const MacStudioShellScreen({required this.section, super.key});

  /// Section being shown.
  final MacStudioSection section;

  /// Width at which the sidebar appears.
  static const double sidebarBreakpoint = 760;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ctrl = ref.read(macStudioProvider.notifier);
    final telemetry = ref.watch(
      macStudioProvider.select((MacStudioState s) => s.telemetry),
    );

    final body = switch (section) {
      MacStudioSection.studio => const StudioControlsView(),
      MacStudioSection.pairing => const PairingView(),
      MacStudioSection.deskView => const DeskViewCalibratorView(),
      MacStudioSection.onboarding => const OnboardingView(),
      MacStudioSection.diagnostics => const DiagnosticsView(),
    };
    void select(MacStudioSection next) => context.go(next.route);
    void compact() {
      unawaited(ctrl.setCompactWindowMode(compact: true));
      context.go('/popover');
    }

    return Scaffold(
      body: SafeArea(
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            if (constraints.maxWidth >= sidebarBreakpoint) {
              return Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  _Sidebar(
                    active: section,
                    telemetry: telemetry,
                    onSelect: select,
                    onCompact: compact,
                  ),
                  const VerticalDivider(width: 1),
                  Expanded(child: body),
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                _TopBar(active: section, onSelect: select),
                const Divider(height: 1),
                Expanded(child: body),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// The small floating controls window.
class MacCompactPopoverScreen extends ConsumerWidget {
  /// Creates a [MacCompactPopoverScreen].
  const MacCompactPopoverScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ctrl = ref.read(macStudioProvider.notifier);
    return Scaffold(
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(
                LensBridgeSpacing.lg,
                LensBridgeSpacing.md,
                LensBridgeSpacing.sm,
                LensBridgeSpacing.md,
              ),
              child: Row(
                children: <Widget>[
                  const Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: LensBridgeWordmark(markSize: 24),
                    ),
                  ),
                  TextButton.icon(
                    onPressed: () {
                      unawaited(ctrl.setCompactWindowMode(compact: false));
                      context.go('/');
                    },
                    icon: const Icon(Icons.open_in_full_rounded, size: 18),
                    label: const Text('Full window'),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            const Expanded(child: StudioControlsView(compact: true)),
          ],
        ),
      ),
    );
  }
}

class _Sidebar extends StatelessWidget {
  const _Sidebar({
    required this.active,
    required this.telemetry,
    required this.onSelect,
    required this.onCompact,
  });

  final MacStudioSection active;
  final TelemetrySnapshot telemetry;
  final ValueChanged<MacStudioSection> onSelect;
  final VoidCallback onCompact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final phone = telemetry.pairedDeviceName;
    final (TallyState tally, String status) = switch (telemetry.phase) {
      _ when phone == null => (TallyState.offline, 'No phone connected'),
      ContinuityPhase.streamingUsb ||
      ContinuityPhase.streamingWifi ||
      ContinuityPhase.failoverHandover => (TallyState.live, 'Live'),
      ContinuityPhase.armed => (TallyState.ready, 'Ready'),
      _ => (TallyState.offline, 'Offline'),
    };

    return ColoredBox(
      color: theme.colorScheme.surfaceContainerLow,
      child: SizedBox(
        width: 236,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            LensBridgeSpacing.md,
            LensBridgeSpacing.xl,
            LensBridgeSpacing.md,
            LensBridgeSpacing.lg,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: LensBridgeSpacing.sm),
                child: LensBridgeWordmark(),
              ),
              const SizedBox(height: LensBridgeSpacing.xl),
              Expanded(
                child: ListView(
                  children: <Widget>[
                    for (final item in MacStudioSection.values)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 2),
                        child: _NavItem(
                          section: item,
                          selected: item == active,
                          onTap: () => onSelect(item),
                        ),
                      ),
                  ],
                ),
              ),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(LensBridgeSpacing.md),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      TallyIndicator(state: tally, label: status),
                      if (phone != null) ...<Widget>[
                        const SizedBox(height: LensBridgeSpacing.xs),
                        Text(phone, style: theme.textTheme.titleSmall),
                        Text(
                          telemetry.transport.label,
                          style: theme.textTheme.bodySmall,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: LensBridgeSpacing.sm),
              TextButton.icon(
                onPressed: onCompact,
                icon: const Icon(
                  Icons.picture_in_picture_alt_rounded,
                  size: 18,
                ),
                label: const Text('Compact view'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({required this.active, required this.onSelect});

  final MacStudioSection active;
  final ValueChanged<MacStudioSection> onSelect;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(LensBridgeSpacing.md),
      child: Wrap(
        spacing: LensBridgeSpacing.xs,
        runSpacing: LensBridgeSpacing.xs,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          const Padding(
            padding: EdgeInsets.only(right: LensBridgeSpacing.md),
            child: LensBridgeMark(size: 28, semanticLabel: 'LensBridge'),
          ),
          for (final item in MacStudioSection.values)
            _NavItem(
              section: item,
              selected: item == active,
              onTap: () => onSelect(item),
            ),
        ],
      ),
    );
  }
}

/// A navigation row: the selected one is raised with a focus-mark tick.
class _NavItem extends StatelessWidget {
  const _NavItem({
    required this.section,
    required this.selected,
    required this.onTap,
  });

  final MacStudioSection section;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final tokens = LensBridgeTokens.of(context);

    return Semantics(
      button: true,
      selected: selected,
      label: section.label,
      excludeSemantics: true,
      child: Material(
        color: selected ? scheme.surfaceContainer : Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(LensBridgeRadii.control),
          side: BorderSide(
            color: selected ? scheme.outlineVariant : Colors.transparent,
          ),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(LensBridgeRadii.control),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48, minWidth: 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: LensBridgeSpacing.sm,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 160),
                    width: 3,
                    height: 18,
                    decoration: BoxDecoration(
                      color: selected ? tokens.focusMark : Colors.transparent,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  const SizedBox(width: LensBridgeSpacing.sm),
                  Icon(section.icon, size: 20, color: scheme.onSurface),
                  const SizedBox(width: LensBridgeSpacing.md),
                  Flexible(
                    child: Text(
                      section.label,
                      style: theme.textTheme.labelLarge?.copyWith(
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w500,
                      ),
                    ),
                  ),
                  const SizedBox(width: LensBridgeSpacing.sm),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
