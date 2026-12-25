import 'package:flutter/material.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

/// Wordmark, the phone's link to its Mac in words, and the pair/setup actions.
class ConnectionHeader extends StatelessWidget {
  /// Creates a [ConnectionHeader].
  const ConnectionHeader({
    required this.deviceModel,
    required this.macName,
    required this.phase,
    required this.mounted,
    required this.canReconnect,
    required this.reconnecting,
    required this.onReconnect,
    required this.onOpenPair,
    required this.onOpenSetup,
    super.key,
  });

  /// This phone's model name.
  final String deviceModel;

  /// The paired Mac's name, or `null` before pairing.
  final String? macName;

  /// Current session phase.
  final ContinuityPhase phase;

  /// Whether the phone sits still on a mount.
  final bool mounted;

  /// Whether a Reconnect button makes sense now.
  final bool canReconnect;

  /// Whether a reconnect is in flight.
  final bool reconnecting;

  /// Reconnects to the paired Mac.
  final VoidCallback onReconnect;

  /// Opens QR pairing.
  final VoidCallback onOpenPair;

  /// Opens phone setup.
  final VoidCallback onOpenSetup;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final (TallyState tally, String status) = switch ((macName, phase)) {
      (final String mac, ContinuityPhase.streamingUsb) ||
      (
        final String mac,
        ContinuityPhase.streamingWifi,
      ) => (TallyState.live, 'Live on $mac'),
      (_, ContinuityPhase.failoverHandover) => (
        TallyState.live,
        'Switching connection…',
      ),
      (final String mac, ContinuityPhase.armed) => (
        TallyState.ready,
        'Connected to $mac',
      ),
      (final String mac, _) => (TallyState.offline, '$mac is offline'),
      (null, _) => (TallyState.offline, 'Not paired with a Mac'),
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            const Expanded(
              child: Align(
                alignment: Alignment.centerLeft,
                child: LensBridgeWordmark(),
              ),
            ),
            IconButton(
              tooltip: 'Pair with a Mac',
              onPressed: onOpenPair,
              icon: const Icon(Icons.qr_code_scanner_rounded),
            ),
            IconButton(
              tooltip: 'Phone setup',
              onPressed: onOpenSetup,
              icon: const Icon(Icons.tune_rounded),
            ),
          ],
        ),
        const SizedBox(height: LensBridgeSpacing.md),
        Wrap(
          spacing: LensBridgeSpacing.md,
          runSpacing: LensBridgeSpacing.sm,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                TallyIndicator(
                  state: tally,
                  label: status,
                  style: theme.textTheme.titleMedium,
                ),
                const SizedBox(height: 2),
                Padding(
                  padding: const EdgeInsets.only(left: 18),
                  child: Text(
                    mounted ? '$deviceModel, on a mount' : deviceModel,
                    style: theme.textTheme.bodySmall,
                  ),
                ),
              ],
            ),
            if (canReconnect)
              OutlinedButton.icon(
                onPressed: reconnecting ? null : onReconnect,
                icon: const Icon(Icons.link_rounded, size: 18),
                label: Text(reconnecting ? 'Reconnecting…' : 'Reconnect'),
              ),
          ],
        ),
      ],
    );
  }
}
