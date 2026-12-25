import 'package:flutter/material.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';

import '../theme/lensbridge_theme.dart';

/// A row of stream readouts (link, frame rate, bitrate, latency, phone
/// battery), each a small label over a tabular value. Wraps on narrow widths.
class TelemetryPillStrip extends StatelessWidget {
  /// Creates a [TelemetryPillStrip].
  const TelemetryPillStrip({
    required this.snapshot,
    this.showReceivedFps = false,
    super.key,
  });

  /// Telemetry to show.
  final TelemetrySnapshot snapshot;

  /// Shows the frame rate the Mac actually receives instead of the phone's
  /// encoder rate. Set on macOS so a stalled stream never reads as live.
  final bool showReceivedFps;

  @override
  Widget build(BuildContext context) {
    final fps = showReceivedFps ? snapshot.receivedFps : snapshot.encodedFps;
    final fpsText = '${fps.toStringAsFixed(0)} fps';
    final mbpsText = '${snapshot.bitrateMbps.toStringAsFixed(1)} Mb/s';
    final rttText = '${snapshot.rttMs.toStringAsFixed(0)} ms';
    final batteryText = snapshot.isCharging
        ? '${snapshot.batteryPercent}%, charging'
        : '${snapshot.batteryPercent}%';

    return Wrap(
      spacing: LensBridgeSpacing.xl,
      runSpacing: LensBridgeSpacing.md,
      children: <Widget>[
        _Readout(
          icon: snapshot.transport.isWired
              ? Icons.usb_rounded
              : Icons.wifi_rounded,
          label: 'Link',
          value: snapshot.transport.label,
          semanticLabel: 'Connected over ${snapshot.transport.label}',
        ),
        _Readout(
          label: 'Frame rate',
          value: fpsText,
          semanticLabel: 'Frame rate $fpsText',
        ),
        _Readout(
          label: 'Bitrate',
          value: mbpsText,
          semanticLabel: 'Video bitrate $mbpsText',
        ),
        _Readout(
          label: 'Latency',
          value: rttText,
          semanticLabel: 'Round-trip latency $rttText',
        ),
        _Readout(
          icon: snapshot.isCharging
              ? Icons.battery_charging_full_rounded
              : Icons.battery_std_rounded,
          label: 'Phone',
          value: batteryText,
          semanticLabel:
              'Phone battery ${snapshot.batteryPercent} percent'
              '${snapshot.isCharging ? ', charging' : ''}, '
              'temperature ${snapshot.thermalState}',
        ),
      ],
    );
  }
}

class _Readout extends StatelessWidget {
  const _Readout({
    required this.label,
    required this.value,
    required this.semanticLabel,
    this.icon,
  });

  final String label;
  final String value;
  final String semanticLabel;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      label: semanticLabel,
      excludeSemantics: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(label, style: theme.textTheme.labelSmall),
          const SizedBox(height: 2),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              if (icon != null) ...<Widget>[
                Icon(icon, size: 16, color: theme.colorScheme.onSurface),
                const SizedBox(width: LensBridgeSpacing.xs),
              ],
              Flexible(
                child: Text(
                  value,
                  style: LensBridgeTheme.tabularMetricStyle(
                    theme.textTheme.titleSmall,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
