import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../state/macos_studio_providers.dart';

/// Wireless `Noise_XXpsk3` QR Pairing and Pure-Rust Wired USB/ADB discovery
/// screen supporting Samsung Galaxy, Xiaomi/Redmi, and Google Pixel devices.
class PairingView extends ConsumerWidget {
  /// Creates a [PairingView].
  const PairingView({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final qrTicket = ref.watch(
      macStudioProvider.select((MacStudioState s) => s.qrTicket),
    );
    final fingerprint = ref.watch(
      macStudioProvider.select((MacStudioState s) => s.hostFingerprint),
    );
    final usbDevices = ref.watch(
      macStudioProvider.select((MacStudioState s) => s.usbDevices),
    );
    final localIps = ref.watch(
      macStudioProvider.select(
        (MacStudioState s) => s.integrationStatus.localIpv4Addresses,
      ),
    );
    final telemetry = ref.watch(
      macStudioProvider.select((MacStudioState s) => s.telemetry),
    );
    final ctrl = ref.read(macStudioProvider.notifier);
    final hasActivePhone =
        telemetry.pairedDeviceName != null &&
        telemetry.phase != ContinuityPhase.idle;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(LensBridgeSpacing.xl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (hasActivePhone) ...<Widget>[
            _ActiveConnectionCard(
              telemetry: telemetry,
              onOpenStudio: () => context.go('/'),
            ),
            const SizedBox(height: LensBridgeSpacing.lg),
          ],
          _QrPairingCard(
            ticket: qrTicket,
            hostFingerprint: fingerprint,
            localIps: localIps,
            onRefreshTicket: () => unawaited(ctrl.regenerateQrTicket()),
          ),
          const SizedBox(height: LensBridgeSpacing.lg),
          _WiredUsbDiscoveryCard(
            devices: usbDevices,
            onRescan: () => unawaited(ctrl.refreshUsbDevices()),
          ),
        ],
      ),
    );
  }
}

class _ActiveConnectionCard extends StatelessWidget {
  const _ActiveConnectionCard({
    required this.telemetry,
    required this.onOpenStudio,
  });

  final TelemetrySnapshot telemetry;
  final VoidCallback onOpenStudio;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final peer = telemetry.pairedDeviceName ?? 'Android Camera';
    final String statusText;
    if (!telemetry.phase.isStreaming) {
      statusText = 'Connected (Standby) · ${telemetry.transport.label}';
    } else if (telemetry.receivedFps > 0) {
      statusText =
          'Live · ${telemetry.transport.label} · '
          '${telemetry.receivedFps.toStringAsFixed(0)} fps';
    } else {
      statusText =
          'Streaming · ${telemetry.transport.label} · waiting for video';
    }

    return HairlineSectionCard(
      title: 'Active Phone Connection',
      trailing: _PairingActionButton(
        icon: Icons.videocam_outlined,
        label: 'Open Preview',
        semanticLabel: 'Open live Studio preview for $peer',
        onTap: onOpenStudio,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            peer,
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: LensBridgeSpacing.xs),
          Text(
            statusText,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

class _QrPairingCard extends StatelessWidget {
  const _QrPairingCard({
    required this.ticket,
    required this.hostFingerprint,
    required this.localIps,
    required this.onRefreshTicket,
  });

  final QrPairingTicket? ticket;
  final String hostFingerprint;
  final List<String> localIps;
  final VoidCallback onRefreshTicket;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final qrUri = ticket?.qrUri ?? 'lensbridge://pair?d=initializing';
    final ipSummary = localIps.join(' · ');

    return HairlineSectionCard(
      title: 'Wireless QR Pairing (Noise_XXpsk3 Mutual Auth)',
      trailing: _PairingActionButton(
        icon: Icons.refresh_rounded,
        label: 'New QR',
        semanticLabel: 'Generate a fresh 5-minute QR pairing ticket',
        onTap: onRefreshTicket,
      ),
      child: Wrap(
        spacing: LensBridgeSpacing.xl,
        runSpacing: LensBridgeSpacing.lg,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          Semantics(
            image: true,
            label:
                'LensBridge encrypted pairing QR code for Mac fingerprint '
                '$hostFingerprint',
            excludeSemantics: true,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: const Color(0xFFFFFFFF),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: theme.colorScheme.outlineVariant),
              ),
              child: Padding(
                padding: const EdgeInsets.all(LensBridgeSpacing.md),
                child: QrImageView(
                  data: qrUri,
                  size: 184,
                  backgroundColor: const Color(0xFFFFFFFF),
                ),
              ),
            ),
          ),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  'Scan with LensBridge on Samsung or Redmi',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: LensBridgeSpacing.sm),
                Text(
                  'Binds a 256-bit ephemeral secret to both X25519 static keys '
                  'so rogue Wi-Fi peers cannot intercept your camera feed. '
                  'Subsequent reconnects complete in 1-RTT via Noise_IK + BLE.',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: LensBridgeSpacing.md),
                Text(
                  'Mac Key Fingerprint: $hostFingerprint · Endpoints: $ipSummary',
                  style: LensBridgeTheme.tabularMetricStyle(
                    theme.textTheme.labelMedium,
                  ),
                ),
                const SizedBox(height: LensBridgeSpacing.md),
                _PairingActionButton(
                  icon: Icons.copy_rounded,
                  label: 'Copy Pairing URI',
                  semanticLabel: 'Copy pairing URI to clipboard',
                  onTap: () =>
                      unawaited(Clipboard.setData(ClipboardData(text: qrUri))),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _WiredUsbDiscoveryCard extends StatelessWidget {
  const _WiredUsbDiscoveryCard({required this.devices, required this.onRescan});

  final List<DiscoveredPeer> devices;
  final VoidCallback onRescan;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return HairlineSectionCard(
      title: 'Zero-ADB Wired USB & AOA 2.0 Devices',
      trailing: _PairingActionButton(
        icon: Icons.usb_rounded,
        label: 'Rescan USB',
        semanticLabel: 'Rescan attached Android USB and ADB phones',
        onTap: onRescan,
      ),
      child: devices.isEmpty
          ? Text(
              'Plug in your Samsung, Redmi, or Android phone via USB-C for '
              'sub-40 ms 1080p60 / 4K60 wired streaming with zero Wi-Fi jitter.',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                for (var i = 0; i < devices.length; i++) ...<Widget>[
                  if (i > 0) const SizedBox(height: LensBridgeSpacing.sm),
                  _UsbPeerTile(peer: devices[i]),
                ],
              ],
            ),
    );
  }
}

class _UsbPeerTile extends StatelessWidget {
  const _UsbPeerTile({required this.peer});

  final DiscoveredPeer peer;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(LensBridgeSpacing.md),
        child: Row(
          children: <Widget>[
            Icon(Icons.phone_android_rounded, color: scheme.primary),
            const SizedBox(width: LensBridgeSpacing.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    peer.displayName,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    '${peer.transport} · ${peer.endpoint}',
                    style: LensBridgeTheme.tabularMetricStyle(
                      theme.textTheme.bodySmall,
                    ).copyWith(color: scheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PairingActionButton extends StatelessWidget {
  const _PairingActionButton({
    required this.icon,
    required this.label,
    required this.semanticLabel,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final String semanticLabel;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: semanticLabel,
      excludeSemantics: true,
      child: Material(
        color: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: scheme.outline),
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
                  Icon(icon, size: 18, color: scheme.onSurface),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      label,
                      style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: scheme.onSurface,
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
