import 'package:flutter/material.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';

import '../theme/lensbridge_theme.dart';

/// Responsive `Wrap`-based telemetry badge strip displaying transport, FPS,
/// bitrate, RTT latency, and phone battery/thermal health with tabular figures.
class TelemetryPillStrip extends StatelessWidget {
  /// Creates a [TelemetryPillStrip].
  const TelemetryPillStrip({
    required this.snapshot,
    this.showReceivedFps = false,
    super.key,
  });

  /// Real-time Continuity telemetry snapshot to render.
  final TelemetrySnapshot snapshot;

  /// Shows the frame rate the Mac actually receives instead of the phone's
  /// encoder rate. Set on macOS so a stalled stream never reads as live.
  final bool showReceivedFps;

  @override
  Widget build(BuildContext context) {
    final isLive = snapshot.phase.isStreaming;
    final fps = showReceivedFps ? snapshot.receivedFps : snapshot.encodedFps;
    final fpsText = '${fps.toStringAsFixed(0)} FPS';
    final mbpsText = '${snapshot.bitrateMbps.toStringAsFixed(1)} Mbps';
    final rttText = '${snapshot.rttMs.toStringAsFixed(1)} ms';
    final batteryLabel = snapshot.isCharging
        ? '${snapshot.batteryPercent}% ⚡'
        : '${snapshot.batteryPercent}%';

    return Wrap(
      spacing: LensBridgeSpacing.sm,
      runSpacing: LensBridgeSpacing.sm,
      children: <Widget>[
        _MetricPill(
          icon: snapshot.transport.isWired ? Icons.usb_rounded : Icons.wifi,
          label: snapshot.transport.label,
          accentHighlight: isLive,
          semanticLabel: 'Active transport ${snapshot.transport.label}',
        ),
        _MetricPill(
          icon: Icons.speed_rounded,
          label: fpsText,
          semanticLabel: 'Frame rate $fpsText',
        ),
        _MetricPill(
          icon: Icons.graphic_eq_rounded,
          label: mbpsText,
          semanticLabel: 'Video bitrate $mbpsText',
        ),
        _MetricPill(
          icon: Icons.timer_outlined,
          label: rttText,
          semanticLabel: 'Round-trip latency $rttText',
        ),
        _MetricPill(
          icon: snapshot.isCharging
              ? Icons.battery_charging_full_rounded
              : Icons.battery_std_rounded,
          label: '$batteryLabel · ${snapshot.thermalState}',
          semanticLabel:
              'Phone battery ${snapshot.batteryPercent} percent, '
              'thermal ${snapshot.thermalState}',
        ),
      ],
    );
  }
}

class _MetricPill extends StatelessWidget {
  const _MetricPill({
    required this.icon,
    required this.label,
    required this.semanticLabel,
    this.accentHighlight = false,
  });

  final IconData icon;
  final String label;
  final String semanticLabel;
  final bool accentHighlight;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bg = accentHighlight
        ? scheme.secondaryContainer
        : scheme.surfaceContainerHighest.withValues(alpha: 0.55);
    final fg = accentHighlight ? scheme.onSecondaryContainer : scheme.onSurface;

    return Semantics(
      label: semanticLabel,
      excludeSemantics: true,
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: LensBridgeSpacing.md,
          vertical: LensBridgeSpacing.sm,
        ),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: scheme.outlineVariant),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(icon, size: 16, color: fg),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                label,
                style: LensBridgeTheme.tabularMetricStyle(
                  Theme.of(context).textTheme.labelMedium,
                ).copyWith(color: fg, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
