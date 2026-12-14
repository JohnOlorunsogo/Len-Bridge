import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

import '../../state/macos_studio_providers.dart';
import '../desk_view/desk_view_calibrator_view.dart';
import '../diagnostics/diagnostics_view.dart';
import '../onboarding/onboarding_view.dart';
import '../pairing/pairing_view.dart';
import 'studio_controls_view.dart';

/// Top-level sections inside the LensBridge macOS Studio application.
enum MacStudioSection {
  /// Live zero-copy preview, optical lenses, and Continuity effects.
  studio('/', 'Studio', Icons.videocam_outlined),

  /// `Noise_XXpsk3` QR pairing and wired USB/ADB discovery.
  pairing('/pairing', 'Pair Phone', Icons.qr_code_2_rounded),

  /// `0.5x` Ultra-Wide Desk View perspective calibrator.
  deskView('/desk-view', 'Desk View', Icons.table_restaurant_outlined),

  /// `CMIOExtension` System Settings & 1-click Virtual Mic installer.
  onboarding('/onboarding', 'Extensions', Icons.extension_outlined),

  /// CoreMediaIO DAL demand, latency, and synthetic `IOSurface` diagnostics.
  diagnostics('/diagnostics', 'Diagnostics', Icons.analytics_outlined);

  const MacStudioSection(this.route, this.label, this.icon);

  /// Declarative `go_router` path.
  final String route;

  /// Accessible navigation label.
  final String label;

  /// Leading Material 3 icon.
  final IconData icon;
}

/// Adaptive macOS Studio shell rendering a vertical sidebar on desktop widths
/// (`>= 760 dp`) and a wrapped navigation header on compact widths.
class MacStudioShellScreen extends ConsumerWidget {
  /// Creates a [MacStudioShellScreen].
  const MacStudioShellScreen({required this.section, super.key});

  /// Active navigation section.
  final MacStudioSection section;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ctrl = ref.read(macStudioProvider.notifier);

    final bodyContent = switch (section) {
      MacStudioSection.studio => const StudioControlsView(),
      MacStudioSection.pairing => const PairingView(),
      MacStudioSection.deskView => const DeskViewCalibratorView(),
      MacStudioSection.onboarding => const OnboardingView(),
      MacStudioSection.diagnostics => const DiagnosticsView(),
    };

    return Scaffold(
      body: SafeArea(
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            final isWide = constraints.maxWidth >= 760;
            if (isWide) {
              return Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  _DesktopSidebar(
                    active: section,
                    onSelect: (MacStudioSection next) => context.go(next.route),
                    onCompactMode: () {
                      unawaited(ctrl.setCompactWindowMode(compact: true));
                      context.go('/popover');
                    },
                  ),
                  const VerticalDivider(width: 1),
                  Expanded(child: bodyContent),
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                _CompactTopNav(
                  active: section,
                  onSelect: (MacStudioSection next) => context.go(next.route),
                ),
                const Divider(height: 1),
                Expanded(child: bodyContent),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// Floating compact Menu Bar controls window (`/popover`).
class MacCompactPopoverScreen extends ConsumerWidget {
  /// Creates a [MacCompactPopoverScreen].
  const MacCompactPopoverScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ctrl = ref.read(macStudioProvider.notifier);
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.all(LensBridgeSpacing.md),
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: LensBridgeSpacing.sm,
                runSpacing: LensBridgeSpacing.sm,
                children: <Widget>[
                  Text(
                    'LensBridge Menu Bar',
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  _NavActionPill(
                    icon: Icons.open_in_full_rounded,
                    label: 'Full Studio',
                    selected: false,
                    borderColor: scheme.outline,
                    onTap: () {
                      unawaited(ctrl.setCompactWindowMode(compact: false));
                      context.go('/');
                    },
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

class _DesktopSidebar extends StatelessWidget {
  const _DesktopSidebar({
    required this.active,
    required this.onSelect,
    required this.onCompactMode,
  });

  final MacStudioSection active;
  final ValueChanged<MacStudioSection> onSelect;
  final VoidCallback onCompactMode;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return SizedBox(
      width: 224,
      child: Padding(
        padding: const EdgeInsets.all(LensBridgeSpacing.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              'LensBridge',
              style: theme.textTheme.titleLarge?.copyWith(
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: LensBridgeSpacing.xs),
            Text(
              'Continuity Camera',
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: LensBridgeSpacing.xl),
            Expanded(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    for (final item in MacStudioSection.values) ...<Widget>[
                      _NavActionPill(
                        icon: item.icon,
                        label: item.label,
                        selected: item == active,
                        onTap: () => onSelect(item),
                      ),
                      const SizedBox(height: LensBridgeSpacing.sm),
                    ],
                  ],
                ),
              ),
            ),
            _NavActionPill(
              icon: Icons.picture_in_picture_alt_rounded,
              label: 'Menu Bar Mode',
              selected: false,
              borderColor: scheme.outline,
              onTap: onCompactMode,
            ),
          ],
        ),
      ),
    );
  }
}

class _CompactTopNav extends StatelessWidget {
  const _CompactTopNav({required this.active, required this.onSelect});

  final MacStudioSection active;
  final ValueChanged<MacStudioSection> onSelect;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(LensBridgeSpacing.md),
      child: Wrap(
        spacing: LensBridgeSpacing.sm,
        runSpacing: LensBridgeSpacing.sm,
        children: <Widget>[
          for (final item in MacStudioSection.values)
            _NavActionPill(
              icon: item.icon,
              label: item.label,
              selected: item == active,
              onTap: () => onSelect(item),
            ),
        ],
      ),
    );
  }
}

class _NavActionPill extends StatelessWidget {
  const _NavActionPill({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.borderColor,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final Color? borderColor;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bg = selected ? scheme.primary : Colors.transparent;
    final fg = selected ? scheme.onPrimary : scheme.onSurface;
    final border =
        borderColor ?? (selected ? scheme.primary : scheme.outlineVariant);

    return Semantics(
      button: true,
      selected: selected,
      label: '$label navigation tab',
      excludeSemantics: true,
      child: Material(
        color: bg,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: border),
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
                  const SizedBox(width: LensBridgeSpacing.sm),
                  Flexible(
                    child: Text(
                      label,
                      style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: fg,
                        fontWeight: FontWeight.w600,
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
