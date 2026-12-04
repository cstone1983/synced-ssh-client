import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshsync/drive_auth.dart';
import 'package:sshsync/main.dart';
import 'package:sshsync/services.dart';
import 'package:sshsync/ui/dialogs.dart';
import 'package:sshsync_core/sshsync_core.dart';

// The same in-memory Drive the core sync tests run against.
import '../../packages/core/test/fake_drive.dart';

/// Google sign-in that always succeeds with the fake Drive's token.
class _FakeAuth implements DriveAuth {
  int signIns = 0, signOuts = 0;
  @override
  Future<void> signIn() async => signIns++;
  @override
  Future<String> token({bool refresh = false}) async => 'good';
  @override
  Future<void> signOut() async => signOuts++;
}

void main() {
  const pass = 'correct horse battery staple';
  final drive = FakeDrive();
  final auth = _FakeAuth();
  final dirs = <Directory>[];

  Future<App> device(String name) async {
    final dir = Directory.systemTemp.createTempSync('sshsync_drive_$name');
    dirs.add(dir);
    return App.start(DialogPrompts(navKey), directory: dir.path);
  }

  setUpAll(() {
    FlutterSecureStorage.setMockInitialValues({});
    SyncService.driveAuthForTests = auth;
    SyncService.driveClientForTests = drive.client;
  });
  tearDownAll(() {
    SyncService.driveAuthForTests = null;
    SyncService.driveClientForTests = null;
    for (final d in dirs) {
      d.deleteSync(recursive: true);
    }
  });

  test('two devices sync through Drive, which only ever holds ciphertext', () async {
    final a = await device('a');
    await a.createVault(pass);
    final host = a.store.put('host', {'nickname': 'web-01', 'host': '10.0.0.5', 'username': 'deploy'});

    await a.sync.connectDrive('Pixel phone');
    expect(a.sync.isDrive, isTrue);
    expect(a.sync.configured, isTrue);
    expect(auth.signIns, 1);
    expect(await a.sync.syncNow(), isTrue);
    expect(drive.files, isNotEmpty);
    final stored = drive.dump();
    for (final secret in ['web-01', '10.0.0.5', 'deploy', 'Pixel phone']) {
      expect(stored, isNot(contains(secret)), reason: '"$secret" must not reach Drive');
    }

    // The invite carries no server and no code: only the sync key.
    final invite = jsonDecode((await a.sync.invite()).payload) as Map<String, dynamic>;
    expect(invite.keys.toSet(), {'sshsync', 'drive', 'sk'});

    // A different vault can't attach to this Drive, with or without the key.
    final other = await device('other');
    await other.createVault(pass);
    await expectLater(other.sync.connectDrive('Other'),
        throwsA(isA<StateError>().having((e) => e.message, 'message', contains('already has'))));
    await expectLater(other.sync.connectDrive('Other', syncKeyText: invite['sk'] as String),
        throwsA(isA<StateError>().having((e) => e.message, 'message', contains('different vault'))));
    expect(other.sync.configured, isFalse);

    // A new device joins with the sync key and the passphrase.
    final b = await device('b');
    await expectLater(b.sync.joinDrive(invite['sk'] as String, 'wrong passphrase here', 'PC'),
        throwsA(isA<CryptoException>()));
    await b.sync.joinDrive(invite['sk'] as String, pass, 'PC');
    expect(b.unlocked, isTrue);
    expect(b.store.get(host)!.str('nickname'), 'web-01');

    // And changes flow back.
    final second = b.store.put('host', {'nickname': 'db-01', 'host': '10.0.0.6'});
    expect(await b.sync.syncNow(), isTrue);
    expect(await a.sync.syncNow(), isTrue);
    expect(a.store.get(second)!.str('nickname'), 'db-01');

    // Removing B stops it; A uploads its copy again for the others.
    final bId = b.sync.config['device_id'] as String;
    await a.sync.removeDevice(bId);
    expect(await b.sync.syncNow(), isFalse);
    expect(b.sync.status!.phase, SyncPhase.revoked);

    // Deleting from Drive empties the folder and stops sync here; local data stays.
    final n = await a.sync.deleteDriveData();
    expect(n, greaterThan(0));
    expect(drive.files, isEmpty);
    expect(a.sync.configured, isFalse);
    expect(a.store.get(host), isNotNull);
    expect(auth.signOuts, greaterThan(0));
  });
}
