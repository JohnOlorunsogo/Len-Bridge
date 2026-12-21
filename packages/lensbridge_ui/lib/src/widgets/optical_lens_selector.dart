import 'package:flutter/material.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';

import '../theme/lensbridge_theme.dart';

/// Accessible `>= 48x48 dp` optical lens selector (`0.5x`, `1x`, `2x`, `3x`).
class OpticalLensSelector extends StatelessWidget {
  /// Creates an [OpticalLensSelector].
  const OpticalLensSelector({
    required this.lenses,
    required this.activeZoomRatio,
    required this.onSelectLens,
    this.activeLensId,
    super.key,
  });

  /// Available optical lens presets.
  final List<CameraLensInfo> lenses;

  /// Currently active optical/digital zoom multiplier.
  final double activeZoomRatio;

  /// Camera ID currently open, when known. Needed when two lenses share a zoom
  /// ratio (a standalone ultra-wide camera opened at 1.0x vs the main camera).
  final String? activeLensId;

  /// Callback fired when the user taps an optical lens pill.
  final ValueChanged<CameraLensInfo> onSelectLens;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: LensBridgeSpacing.sm,
      runSpacing: LensBridgeSpacing.sm,
      children: <Widget>[
        for (final lens in lenses)
          _LensPillButton(
            lens: lens,
            isSelected:
                (activeLensId == null || lens.lensId == activeLensId) &&
                (lens.zoomRatio - activeZoomRatio).abs() < 0.15,
            onTap: () => onSelectLens(lens),
          ),
      ],
    );
  }
}

class _LensPillButton extends StatelessWidget {
  const _LensPillButton({
    required this.lens,
    required this.isSelected,
    required this.onTap,
  });

  final CameraLensInfo lens;
  final bool isSelected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bg = isSelected ? scheme.primary : Colors.transparent;
    final fg = isSelected ? scheme.onPrimary : scheme.onSurface;

    return Semantics(
      button: true,
      selected: isSelected,
      label: '${lens.label} optical camera lens',
      excludeSemantics: true,
      child: Material(
        color: bg,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: isSelected ? scheme.primary : scheme.outline),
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
              child: Center(
                widthFactor: 1,
                child: Text(
                  lens.label,
                  style: LensBridgeTheme.tabularMetricStyle(
                    Theme.of(context).textTheme.labelLarge,
                  ).copyWith(color: fg, fontWeight: FontWeight.w700),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
