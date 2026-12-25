import 'package:flutter/material.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';

import 'segmented_choice.dart';

/// Picks the phone's camera lens (`0.5x`, `1x`, `2x`, `3x`).
class OpticalLensSelector extends StatelessWidget {
  /// Creates an [OpticalLensSelector].
  const OpticalLensSelector({
    required this.lenses,
    required this.activeZoomRatio,
    required this.onSelectLens,
    this.activeLensId,
    this.expand = false,
    super.key,
  });

  /// Lenses the phone reported.
  final List<CameraLensInfo> lenses;

  /// Current zoom ratio.
  final double activeZoomRatio;

  /// Camera ID currently open, when known. Needed when two lenses share a zoom
  /// ratio (a standalone ultra-wide camera opened at 1.0x vs the main camera).
  final String? activeLensId;

  /// Called when a lens is tapped.
  final ValueChanged<CameraLensInfo> onSelectLens;

  /// Stretches the lenses across the full width.
  final bool expand;

  @override
  Widget build(BuildContext context) {
    CameraLensInfo? active;
    for (final lens in lenses) {
      if ((activeLensId == null || lens.lensId == activeLensId) &&
          (lens.zoomRatio - activeZoomRatio).abs() < 0.15) {
        active = lens;
        break;
      }
    }

    return SegmentedChoice<CameraLensInfo>(
      expand: expand,
      selected: active,
      onSelected: onSelectLens,
      segments: <ChoiceSegment<CameraLensInfo>>[
        for (final lens in lenses)
          ChoiceSegment<CameraLensInfo>(
            value: lens,
            label: lens.label,
            semanticLabel: '${lens.label} lens',
            tabular: true,
          ),
      ],
    );
  }
}
