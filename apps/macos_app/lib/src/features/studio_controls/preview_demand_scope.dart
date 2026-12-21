import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/macos_studio_providers.dart';

/// Keeps the phone camera running for the Mac preview only while [child]
/// (the live preview) is mounted. Leaving the Studio tab lets the phone drop
/// to armed standby.
class PreviewDemandScope extends ConsumerStatefulWidget {
  /// Creates a [PreviewDemandScope].
  const PreviewDemandScope({required this.child, super.key});

  /// The preview UI.
  final Widget child;

  @override
  ConsumerState<PreviewDemandScope> createState() => _PreviewDemandScopeState();
}

class _PreviewDemandScopeState extends ConsumerState<PreviewDemandScope> {
  late final MacStudioController _controller;

  @override
  void initState() {
    super.initState();
    _controller = ref.read(macStudioProvider.notifier)..attachPreviewView();
  }

  @override
  void dispose() {
    _controller.detachPreviewView();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
