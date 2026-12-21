import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:macos_app/src/services/resilient_key_vault.dart';

class _FailingKeychain implements KeychainStore {
  @override
  Future<String?> read(String key) async =>
      throw Exception('PlatformException(-34018, errSecMissingEntitlement)');

  @override
  Future<void> write(String key, String value) async =>
      throw Exception('PlatformException(-34018, errSecMissingEntitlement)');
}

class _MapKeychain implements KeychainStore {
  final Map<String, String> map = <String, String>{};

  @override
  Future<String?> read(String key) async => map[key];

  @override
  Future<void> write(String key, String value) async => map[key] = value;
}

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('lb_vault'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('identity survives a relaunch when Keychain refuses (-34018)', () async {
    final file = File('${dir.path}/sub/secrets.json');
    final first = ResilientKeyVault(keychain: _FailingKeychain(), fallbackFile: file);
    await first.writeSecret('priv', 'AAAA');
    await first.writeSecret('pub', 'BBBB');

    // New process: fresh vault instance over the same file.
    final relaunched =
        ResilientKeyVault(keychain: _FailingKeychain(), fallbackFile: file);
    expect(await relaunched.readSecret('priv'), 'AAAA');
    expect(await relaunched.readSecret('pub'), 'BBBB');
    expect(await relaunched.readSecret('missing'), isNull);
  });

  test('working Keychain is preferred and stale file copies are removed',
      () async {
    final file = File('${dir.path}/secrets.json');
    await ResilientKeyVault(keychain: _FailingKeychain(), fallbackFile: file)
        .writeSecret('priv', 'OLD');

    final keychain = _MapKeychain();
    final vault = ResilientKeyVault(keychain: keychain, fallbackFile: file);
    expect(await vault.readSecret('priv'), 'OLD', reason: 'migrates from file');
    await vault.writeSecret('priv', 'NEW');
    expect(keychain.map['priv'], 'NEW');
    expect(file.readAsStringSync(), isNot(contains('OLD')));
  });
}
