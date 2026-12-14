import 'package:flutter/widgets.dart';
import 'package:go_router/go_router.dart';

import '../features/studio_controls/mac_studio_shell_screen.dart';

/// Creates the declarative [GoRouter] for the LensBridge macOS Studio & Menu
/// Bar application.
GoRouter createMacStudioRouter({String initialLocation = '/'}) => GoRouter(
  initialLocation: initialLocation,
  routes: <RouteBase>[
    GoRoute(
      path: '/',
      builder: (BuildContext context, GoRouterState state) =>
          const MacStudioShellScreen(section: MacStudioSection.studio),
    ),
    GoRoute(
      path: '/pairing',
      builder: (BuildContext context, GoRouterState state) =>
          const MacStudioShellScreen(section: MacStudioSection.pairing),
    ),
    GoRoute(
      path: '/desk-view',
      builder: (BuildContext context, GoRouterState state) =>
          const MacStudioShellScreen(section: MacStudioSection.deskView),
    ),
    GoRoute(
      path: '/onboarding',
      builder: (BuildContext context, GoRouterState state) =>
          const MacStudioShellScreen(section: MacStudioSection.onboarding),
    ),
    GoRoute(
      path: '/diagnostics',
      builder: (BuildContext context, GoRouterState state) =>
          const MacStudioShellScreen(section: MacStudioSection.diagnostics),
    ),
    GoRoute(
      path: '/popover',
      builder: (BuildContext context, GoRouterState state) =>
          const MacCompactPopoverScreen(),
    ),
  ],
);
