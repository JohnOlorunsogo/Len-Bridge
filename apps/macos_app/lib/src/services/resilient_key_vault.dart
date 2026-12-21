import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'macos_native_channel.dart';

/// Keychain-first [SecureKeyVault] with a file fallback.
///
/// Unsigned or ad-hoc-signed builds lack the `keychain-access-groups`
/// entitlement, so every Keychain call fails with `errSecMissingEntitlement`
/// (-34018). The old vault swallowed that, so the Mac generated a new Noise
/// identity on every launch and every pinned phone's IK reconnect failed until
/// it was re-paired. When Keychain refuses, secrets go to a JSON file inside
/// the app's sandbox container instead (readable only by this user and app,
/// and encrypted at rest by FileVault).
class ResilientKeyVault implements SecureKeyVault {
  /// Creates a vault that tries [keychain] first and falls back to
  /// [fallbackFile] (default: [defaultFallbackFile]).
  ResilientKeyVault({KeychainStore? keychain, File? fallbackFile})
      : _keychain = keychain ?? const FlutterKeychainStore(),
        _file = fallbackFile ?? defaultFallbackFile();

  final KeychainStore _keychain;
  final File _file;

  /// `~/Library/Application Support/LensBridge/secrets.json`; inside the
  /// sandbox `HOME` is the app's container, so this stays private to the app.
  static File defaultFallbackFile() {
    final home = Platform.environment['HOME'] ?? Directory.systemTemp.path;
    return File('$home/Library/Application Support/LensBridge/secrets.json');
  }

  @override
  Future<String?> readSecret(String key) async {
    try {
      final value = await _keychain.read(key);
      if (value != null) return value;
    } on Object catch (e) {
      debugPrint('[LensBridge] Keychain read failed for $key: $e');
    }
    return (await _readFile())[key];
  }

  @override
  Future<void> writeSecret(String key, String value) async {
    try {
      await _keychain.write(key, value);
      // Keychain works: drop any stale fallback copy.
      final map = await _readFile();
      if (map.remove(key) != null) await _writeFile(map);
      return;
    } on Object catch (e) {
      debugPrint('[LensBridge] Keychain write failed for $key, using file: $e');
    }
    final map = await _readFile()
      ..[key] = value;
    await _writeFile(map);
  }

  Future<Map<String, String>> _readFile() async {
    try {
      if (!_file.existsSync()) return <String, String>{};
      final decoded = jsonDecode(await _file.readAsString());
      if (decoded is! Map) return <String, String>{};
      return decoded.map((k, v) => MapEntry(k.toString(), v.toString()));
    } on Object catch (e) {
      debugPrint('[LensBridge] Unreadable secret fallback file: $e');
      return <String, String>{};
    }
  }

  Future<void> _writeFile(Map<String, String> map) async {
    await _file.parent.create(recursive: true);
    // Write-then-rename so a crash never leaves a half-written identity.
    final tmp = File('${_file.path}.tmp');
    await tmp.writeAsString(jsonEncode(map), flush: true);
    await tmp.rename(_file.path);
  }
}

/// Minimal Keychain surface; throws when Keychain refuses (unlike
/// [FlutterSecureKeyVault], which swallows errors).
abstract interface class KeychainStore {
  /// Reads [key], or `null` if absent. Throws if Keychain is unavailable.
  Future<String?> read(String key);

  /// Writes [key]. Throws if Keychain is unavailable.
  Future<void> write(String key, String value);
}

/// [KeychainStore] backed by `flutter_secure_storage`.
class FlutterKeychainStore implements KeychainStore {
  /// Creates a [FlutterKeychainStore].
  const FlutterKeychainStore([this._storage = const FlutterSecureStorage()]);

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);
}
