import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lensbridge_ui/lensbridge_ui.dart';

import 'routing/macos_router.dart';
import 'state/macos_studio_providers.dart';

/// Root Material 3 application widget for LensBridge macOS Host & Menu Bar.
class LensBridgeMacStudioApp extends ConsumerStatefulWidget {
  /// Creates a [LensBridgeMacStudioApp].
  const LensBridgeMacStudioApp({
    this.themeMode = ThemeMode.system,
    this.initialRoute = '/',
    super.key,
  });

  /// Active Material 3 theme mode (`light`, `dark`, or `system`).
  final ThemeMode themeMode;

  /// Initial route loaded by `go_router`.
  final String initialRoute;

  @override
  ConsumerState<LensBridgeMacStudioApp> createState() =>
      _LensBridgeMacStudioAppState();
}

class _LensBridgeMacStudioAppState
    extends ConsumerState<LensBridgeMacStudioApp> {
  late final GoRouter _router = createMacStudioRouter(
    initialLocation: widget.initialRoute,
  );
  StreamSubscription<String>? _menuNavSub;

  @override
  void initState() {
    super.initState();
    final native = ref.read(macNativeClientProvider);
    _menuNavSub = native.menuBarRoutes.listen(_router.go);
  }

  @override
  void dispose() {
    unawaited(_menuNavSub?.cancel());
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
