import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

import '../../state/macos_studio_providers.dart';

/// Stream, clock and CoreMediaIO internals, plus the test pattern.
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
    final theme = Theme.of(context);

    final sections = <(String, List<(String, String)>)>[
      (
        'Connection',
        <(String, String)>[
          ('Session phase', telemetry.phase.name),
          ('Link', telemetry.transport.label),
          ('Round-trip time', '${telemetry.rttMs.toStringAsFixed(2)} ms'),
          (
            'Packet loss after repair',
            '${telemetry.packetLossPercent.toStringAsFixed(2)} %',
          ),
          ('Mac key fingerprint', fingerprint),
        ],
      ),
      (
        'Video',
        <(String, String)>[
          (
            'Format apps asked for',
            '${telemetry.requestedWidth}×${telemetry.requestedHeight} '
                'at ${telemetry.requestedFps} fps',
          ),
          (
            'Target bitrate',
            '${telemetry.bitrateMbps.toStringAsFixed(1)} Mb/s',
          ),
          (
            'Frames received on the Mac',
            '${telemetry.receivedFps.toStringAsFixed(1)} fps',
          ),
          (
            'Frames encoded on the phone',
            '${telemetry.encodedFps.toStringAsFixed(1)} fps',
          ),
          ('Apps using the camera', '${telemetry.cmioConsumerCount}'),
        ],
      ),
      (
        'Phone',
        <(String, String)>[
          (
            'Mount sensor',
            telemetry.stationaryMountActive ? 'On a mount' : 'Hand-held',
          ),
          ('Battery', '${telemetry.batteryPercent}%'),
          ('Temperature', telemetry.thermalState),
        ],
      ),
    ];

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
                  'Diagnostics',
                  style: theme.textTheme.headlineMedium,
                ),
              ),
              const SizedBox(height: LensBridgeSpacing.xl),
              HairlineSectionCard(
                child: ContinuityEffectTile(
                  icon: Icons.grid_view_rounded,
                  title: 'Test pattern',
                  subtitle:
                      'Sends moving test frames through the effects and '
                      'LensBridge Camera, no phone needed',
                  enabled: diagnosticOn,
                  onChanged: (_) => unawaited(ctrl.toggleDiagnosticPattern()),
                ),
              ),
              for (final (title, rows) in sections) ...<Widget>[
                const SizedBox(height: LensBridgeSpacing.lg),
                HairlineSectionCard(
                  title: title,
                  child: Column(
                    children: <Widget>[
                      for (var i = 0; i < rows.length; i++) ...<Widget>[
                        if (i > 0) const Divider(),
                        _MetricRow(label: rows[i].$1, value: rows[i].$2),
                      ],
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _MetricRow extends StatelessWidget {
  const _MetricRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: LensBridgeSpacing.sm + 2),
      child: SizedBox(
        width: double.infinity,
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
            SelectableText(
              value,
              style: LensBridgeTheme.tabularMetricStyle(
                theme.textTheme.bodyMedium,
              ).copyWith(fontWeight: FontWeight.w600),
            ),
          ],
        ),
      ),
    );
  }
}
