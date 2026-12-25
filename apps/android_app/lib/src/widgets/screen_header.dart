import 'package:flutter/material.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

/// Back button and page title for the phone's secondary screens.
class ScreenHeader extends StatelessWidget {
  /// Creates a [ScreenHeader].
  const ScreenHeader({required this.title, required this.onBack, super.key});

  /// Page title.
  final String title;

  /// Returns to the previous screen.
  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: <Widget>[
        IconButton(
          tooltip: 'Back',
          onPressed: onBack,
          icon: const Icon(Icons.arrow_back_rounded),
        ),
        const SizedBox(width: LensBridgeSpacing.xs),
        Expanded(
          child: Semantics(
            header: true,
            child: Text(
              title,
              style: Theme.of(context).textTheme.headlineSmall,
            ),
          ),
        ),
      ],
    );
  }
}
