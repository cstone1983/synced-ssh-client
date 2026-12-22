import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshsync/main.dart';
import 'package:sshsync/services.dart';
import 'package:sshsync/ui/dialogs.dart';
import 'package:sshsync_core/sshsync_core.dart';

void main() {
  const pass = 'correct horse battery staple', next = 'a different long passphrase';
  final dirs = <Directory>[];

  setUpAll(() => FlutterSecureStorage.setMockInitialValues({}));
  tearDownAll(() {
    for (final d in dirs) {
      d.deleteSync(recursive: true);
    }
  });

  Future<App> device() async {
    final dir = Directory.systemTemp.createTempSync('sshsync_pass');
    dirs.add(dir);
    final app = await App.start(DialogPrompts(navKey), directory: dir.path);
    await app.createVault(pass);
    return app;
  }

  String savePassword(App app) =>
      app.store.put(RecordType.credential, {'label': 'web', 'username': 'root', 'password': 's3cret'});

  test('locking at any moment of a passphrase change keeps the passwords readable', () async {
    for (final ms in [0, 40, 120, 250, 400, 600]) {
      final app = await device();
      final id = savePassword(app);
      final changing = app.changePassphrase(pass, next);
      await Future<void>.delayed(Duration(milliseconds: ms));
      app.lock();
      await changing;

      await expectLater(app.unlock(pass), throwsA(isA<CryptoException>()));
      await app.unlock(next);
      expect(app.store.get(id)!.str('password'), 's3cret', reason: 'locked after $ms ms');
    }
  });

  test('a wrong current passphrase changes nothing', () async {
    final app = await device();
    final before = app.store.kvGet('keyslot');
    await expectLater(app.changePassphrase('not it at all', next), throwsA(isA<CryptoException>()));
    expect(app.store.kvGet('keyslot'), before);
    expect(app.unlocked, isTrue);
  });

  test('a keyslot with the wrong key inside is refused, and can be repaired', () async {
    final app = await device();
    final id = savePassword(app);
    // Another key under the right passphrase and vault id.
    final other = Vault(app.crypto)..unlockWithKey(Uint8List.fromList(List.filled(32, 9)));
    app.store.kvSet('keyslot', (await other.changePassphrase(app.keyslot!, pass)).encode());

    // Still unlocked with the real key: changing the passphrase repairs it.
    final bad = app.store.kvGet('keyslot');
    await app.changePassphrase(pass, next);
    app.lock();
    await app.unlock(next);
    expect(app.store.get(id)!.str('password'), 's3cret');

    // Locked with the bad one: say so rather than open onto nothing.
    app.store.kvSet('keyslot', bad);
    app.lock();
    await expectLater(app.unlock(pass), throwsA(isA<KeyslotDamaged>()));
    expect(app.unlocked, isFalse);
  });
}
