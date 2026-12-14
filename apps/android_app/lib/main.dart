import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lensbridge_ffi/lensbridge_ffi.dart';
import 'package:logging/logging.dart';

import 'src/android_companion_app.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  Logger.root.level = Level.INFO;
  await RustBridgeControllerClient.ensureInitialized();
  runApp(const ProviderScope(child: LensBridgeAndroidApp()));
}
