import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

import 'routing/android_router.dart';

/// Root Material 3 widget for the LensBridge Android Companion application.
class LensBridgeAndroidApp extends StatefulWidget {
  /// Creates a [LensBridgeAndroidApp].
  const LensBridgeAndroidApp({
    this.themeMode = ThemeMode.system,
    this.initialRoute = '/',
    super.key,
  });

  /// Active Material 3 theme mode.
  final ThemeMode themeMode;

  /// Initial `go_router` route.
  final String initialRoute;

  @override
  State<LensBridgeAndroidApp> createState() => _LensBridgeAndroidAppState();
}

class _LensBridgeAndroidAppState extends State<LensBridgeAndroidApp> {
  late final GoRouter _router = createAndroidCompanionRouter(
    initialLocation: widget.initialRoute,
  );

  @override
  void dispose() {
    _router.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp.router(
      title: 'LensBridge',
      debugShowCheckedModeBanner: false,
      theme: LensBridgeTheme.light(),
      darkTheme: LensBridgeTheme.dark(),
      themeMode: widget.themeMode,
      routerConfig: _router,
    );
  }
}
