import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

import '../../state/macos_studio_providers.dart';

/// Engineering diagnostics view exposing CoreMediaIO DAL demand properties,
/// Kalman clock & packet-loss health, and synthetic `IOSurface` Sink injection.
class DiagnosticsView extends ConsumerWidget {
  /// Creates a [DiagnosticsView].
  const DiagnosticsView({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final telemetry = ref.watch(
      macStudioProvider.select((MacStudioState s) => s.telemetry),
    );
    final diagnosticOn = ref.watch(
      macStudioProvider.select((MacStudioState s) => s.diagnosticFeedEnabled),
    );
    final fingerprint = ref.watch(
      macStudioProvider.select((MacStudioState s) => s.hostFingerprint),
    );
    final ctrl = ref.read(macStudioProvider.notifier);

    final rows = <(String, String)>[
      ('Continuity Session Phase', telemetry.phase.name),
      ('Active Transport Pipe', telemetry.transport.label),
      (
        'DAL Consumer Clients (4cc_clnt_glob_0000)',
        '${telemetry.cmioConsumerCount}',
      ),
      (
        'Negotiated Consumer Format (4cc_fmti_glob_0000)',
        '${telemetry.requestedWidth}x${telemetry.requestedHeight}'
            '@${telemetry.requestedFps}',
      ),
      (
        'Target Video Bitrate',
        '${telemetry.bitrateMbps.toStringAsFixed(1)} Mbps',
      ),
      (
        'Received Frame Rate (Mac)',
        '${telemetry.receivedFps.toStringAsFixed(1)} FPS',
      ),
      (
        'Phone Encoder Frame Rate',
        '${telemetry.encodedFps.toStringAsFixed(1)} FPS',
      ),
      ('Kalman RTT Estimate', '${telemetry.rttMs.toStringAsFixed(2)} ms'),
      (
        'Residual Packet Loss',
        '${telemetry.packetLossPercent.toStringAsFixed(2)} %',
      ),
      (
        'Phone Lid-Mount Gyro Trigger',
        telemetry.stationaryMountActive ? 'Mounted (Armed)' : 'Handheld / Idle',
      ),
      ('Mac Static X25519 Fingerprint', fingerprint),
    ];

    return SingleChildScrollView(
      padding: const EdgeInsets.all(LensBridgeSpacing.xl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          HairlineSectionCard(
            title: 'CoreMediaIO & Transport Diagnostics',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                ContinuityEffectTile(
                  icon: Icons.science_outlined,
                  title: 'Inject 30fps IOSurface Diagnostic Pattern',
                  subtitle:
                      'Pushes synthetic Metal-compatible frames through '
                      'FrameProcessorPipeline and CMIOSinkConnector',
                  enabled: diagnosticOn,
                  onChanged: (_) => unawaited(ctrl.toggleDiagnosticPattern()),
                ),
                const SizedBox(height: LensBridgeSpacing.lg),
                for (final (label, value) in rows)
                  _DiagnosticMetricRow(label: label, value: value),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _DiagnosticMetricRow extends StatelessWidget {
  const _DiagnosticMetricRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: LensBridgeSpacing.sm),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        spacing: LensBridgeSpacing.md,
        runSpacing: LensBridgeSpacing.xs,
        children: <Widget>[
          Text(
            label,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          Text(
            value,
            style: LensBridgeTheme.tabularMetricStyle(
              theme.textTheme.bodyMedium,
            ).copyWith(fontWeight: FontWeight.w700),
          ),
        ],
      ),
    );
  }
}
