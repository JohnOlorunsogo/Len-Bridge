import 'package:flutter/widgets.dart';
import 'package:go_router/go_router.dart';

import '../features/blackout/oled_blackout_screen.dart';
import '../features/pairing/qr_pair_screen.dart';
import '../features/setup/companion_setup_screen.dart';
import '../features/viewfinder/android_viewfinder_screen.dart';

/// Creates the declarative [GoRouter] for the LensBridge Android Companion app.
GoRouter createAndroidCompanionRouter({String initialLocation = '/'}) =>
    GoRouter(
      initialLocation: initialLocation,
      routes: <RouteBase>[
        GoRoute(
          path: '/',
          builder: (BuildContext context, GoRouterState state) =>
              const AndroidViewfinderScreen(),
        ),
        GoRoute(
          path: '/pair',
          builder: (BuildContext context, GoRouterState state) =>
              const QrPairScreen(),
        ),
        GoRoute(
          path: '/blackout',
          builder: (BuildContext context, GoRouterState state) =>
              const OledBlackoutScreen(),
        ),
        GoRoute(
          path: '/setup',
          builder: (BuildContext context, GoRouterState state) =>
              const CompanionSetupScreen(),
        ),
      ],
    );
