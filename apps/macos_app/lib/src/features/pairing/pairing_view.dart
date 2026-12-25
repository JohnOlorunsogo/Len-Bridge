import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../state/macos_studio_providers.dart';

/// Pairs a phone by QR code, and lists phones plugged in over USB.
class PairingView extends ConsumerWidget {
  /// Creates a [PairingView].
  const PairingView({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(macStudioProvider);
    final ctrl = ref.read(macStudioProvider.notifier);
    final telemetry = s.telemetry;
    final hasActivePhone =
        telemetry.pairedDeviceName != null &&
        telemetry.phase != ContinuityPhase.idle;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(LensBridgeSpacing.xl),
      child: Align(
        alignment: Alignment.topLeft,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 920),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Semantics(
                header: true,
                child: Text(
                  'Pair a phone',
                  style: Theme.of(context).textTheme.headlineMedium,
                ),
              ),
              const SizedBox(height: LensBridgeSpacing.lg),
              if (hasActivePhone) ...<Widget>[
                _ConnectedPhoneCard(
                  telemetry: telemetry,
                  onOpenCamera: () => context.go('/'),
                ),
                const SizedBox(height: LensBridgeSpacing.lg),
              ],
              _QrCard(
                ticket: s.qrTicket,
                fingerprint: s.hostFingerprint,
                localIps: s.integrationStatus.localIpv4Addresses,
                onNewCode: () => unawaited(ctrl.regenerateQrTicket()),
              ),
              const SizedBox(height: LensBridgeSpacing.lg),
              _UsbCard(
                devices: s.usbDevices,
                onRescan: () => unawaited(ctrl.refreshUsbDevices()),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ConnectedPhoneCard extends StatelessWidget {
  const _ConnectedPhoneCard({
    required this.telemetry,
    required this.onOpenCamera,
  });

  final TelemetrySnapshot telemetry;
  final VoidCallback onOpenCamera;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final phone = telemetry.pairedDeviceName ?? 'Android phone';
    final link = telemetry.transport.label;
    final (TallyState tally, String status) = !telemetry.phase.isStreaming
        ? (TallyState.ready, 'Connected over $link, waiting for an app')
        : telemetry.receivedFps > 0
        ? (
            TallyState.live,
            'Live over $link, '
                '${telemetry.receivedFps.toStringAsFixed(0)} fps',
          )
        : (TallyState.live, 'Starting over $link, waiting for video');

    return HairlineSectionCard(
      title: 'Connected phone',
      trailing: FilledButton.icon(
        onPressed: onOpenCamera,
        icon: const Icon(Icons.videocam_outlined, size: 18),
        label: const Text('Open camera'),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(phone, style: theme.textTheme.titleLarge),
          const SizedBox(height: LensBridgeSpacing.xs),
          TallyIndicator(
            state: tally,
            label: status,
            style: theme.textTheme.bodyMedium,
          ),
        ],
      ),
    );
  }
}

class _QrCard extends StatelessWidget {
  const _QrCard({
    required this.ticket,
    required this.fingerprint,
    required this.localIps,
    required this.onNewCode,
  });

  final QrPairingTicket? ticket;
  final String fingerprint;
  final List<String> localIps;
  final VoidCallback onNewCode;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = LensBridgeTokens.of(context);
    final qrUri = ticket?.qrUri ?? 'lensbridge://pair?d=initializing';
    final steps = <String>[
      'Open LensBridge on your Android phone.',
      'Tap the scan button at the top.',
      'Point the phone at this code.',
    ];

    final code = Semantics(
      image: true,
      label: 'Pairing QR code for this Mac, fingerprint $fingerprint',
      excludeSemantics: true,
      child: Container(
        padding: const EdgeInsets.all(LensBridgeSpacing.lg),
        decoration: BoxDecoration(
          color: const Color(0xFFFFFFFF),
          borderRadius: BorderRadius.circular(LensBridgeRadii.panel),
          border: Border.all(color: tokens.focusMark, width: 3),
        ),
        child: QrImageView(
          data: qrUri,
          size: 196,
          backgroundColor: const Color(0xFFFFFFFF),
        ),
      ),
    );

    final instructions = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text('Scan with your phone', style: theme.textTheme.headlineSmall),
        const SizedBox(height: LensBridgeSpacing.md),
        for (var i = 0; i < steps.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: LensBridgeSpacing.sm),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                SizedBox(
                  width: 24,
                  child: Text(
                    '${i + 1}.',
                    style: LensBridgeTheme.tabularMetricStyle(
                      theme.textTheme.bodyLarge,
                    ).copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                Expanded(
                  child: Text(steps[i], style: theme.textTheme.bodyLarge),
                ),
              ],
            ),
          ),
        const SizedBox(height: LensBridgeSpacing.sm),
        Text(
          'The code works for 5 minutes. After that, the phone reconnects '
          'on its own.',
          style: theme.textTheme.bodySmall,
        ),
        const SizedBox(height: LensBridgeSpacing.md),
        Wrap(
          spacing: LensBridgeSpacing.sm,
          runSpacing: LensBridgeSpacing.sm,
          children: <Widget>[
            OutlinedButton.icon(
              onPressed: onNewCode,
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('New code'),
            ),
            TextButton.icon(
              onPressed: () =>
                  unawaited(Clipboard.setData(ClipboardData(text: qrUri))),
              icon: const Icon(Icons.copy_rounded, size: 18),
              label: const Text('Copy pairing link'),
            ),
          ],
        ),
        const SizedBox(height: LensBridgeSpacing.md),
        Text(
          'Mac fingerprint $fingerprint\n${localIps.join(', ')}',
          style: LensBridgeTheme.tabularMetricStyle(theme.textTheme.bodySmall),
        ),
      ],
    );

    return HairlineSectionCard(
      padding: const EdgeInsets.all(LensBridgeSpacing.xl),
      child: Wrap(
        spacing: LensBridgeSpacing.xxl,
        runSpacing: LensBridgeSpacing.xl,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          code,
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: instructions,
          ),
        ],
      ),
    );
  }
}

class _UsbCard extends StatelessWidget {
  const _UsbCard({required this.devices, required this.onRescan});

  final List<DiscoveredPeer> devices;
  final VoidCallback onRescan;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return HairlineSectionCard(
      title: 'Connect with a cable',
      description:
          'Turn on USB debugging on the phone and plug it in. A cable is '
          'steadier than Wi-Fi and charges the phone.',
      trailing: OutlinedButton.icon(
        onPressed: onRescan,
        icon: const Icon(Icons.usb_rounded, size: 18),
        label: const Text('Rescan'),
      ),
      child: devices.isEmpty
          ? Row(
              children: <Widget>[
                const BrandIllustration(BrandIllustrationKind.cable, width: 96),
                const SizedBox(width: LensBridgeSpacing.lg),
                Expanded(
                  child: Text(
                    'No phone plugged in.',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            )
          : Column(
              children: <Widget>[
                for (var i = 0; i < devices.length; i++) ...<Widget>[
                  if (i > 0) const Divider(),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      Icons.phone_android_rounded,
                      color: scheme.onSurface,
                    ),
                    title: Text(
                      devices[i].displayName,
                      style: theme.textTheme.titleSmall,
                    ),
                    subtitle: Text(
                      '${devices[i].transport}, ${devices[i].endpoint}',
                      style: LensBridgeTheme.tabularMetricStyle(
                        theme.textTheme.bodySmall,
                      ),
                    ),
                  ),
                ],
              ],
            ),
    );
  }
}
