// Exporting a saved private key: only after a fresh check of who is there.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshsync/main.dart';
import 'package:sshsync/platform.dart';
import 'package:sshsync/services.dart';
import 'package:sshsync/ui/dialogs.dart';
import 'package:sshsync/ui/vault.dart';
import 'package:sshsync_core/sshsync_core.dart';

/// Secure storage with a fingerprint prompt that answers as told.
class _FakeSecure extends SecureStore {
  ({BioRead state, String? key}) answer = (state: BioRead.failed, key: null);
  int prompts = 0;
  @override
  Future<({BioRead state, String? key})> readBiometricKey() async {
    prompts++;
    return answer;
  }
}

void main() {
  const pass = 'correct horse battery staple';
  late App app;
  late Directory dir;
  late KeyInfo key;
  late String id;
  final secure = _FakeSecure();
  final files = <String, String>{};

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('sshsync_export');
    App.secureForTests = secure;
    app = await App.start(DialogPrompts(navKey), directory: dir.path);
    await app.createVault(pass);
    key = Keys.generateEd25519(app.crypto, comment: 'me@pc');
    id = app.store.put(RecordType.credential, {
      'label': 'Homelab key',
      'username': 'root',
      'private_key': key.privatePem,
      'public_key': key.publicLine,
      'key_type': key.type,
      'key_fingerprint': key.fingerprint,
    });
    secure
      ..prompts = 0
      ..answer = (state: BioRead.failed, key: null);
    files.clear();
    saveFileForTests = (name, bytes) async {
      files[name] = utf8.decode(Uint8List.fromList(bytes));
      return true;
    };
  });
  tearDown(() {
    saveFileForTests = null;
    App.secureForTests = null;
    dir.deleteSync(recursive: true);
  });

  /// The passphrase check runs on another isolate, in real time.
  Future<void> until(WidgetTester tester, bool Function() ok) async {
    for (var i = 0; i < 200 && !ok(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(ok(), isTrue, reason: 'timed out');
  }

  /// The real app, on the credential's page, with "Export private key" and
  /// its warning tapped through.
  Future<void> start(WidgetTester tester) async {
    tester.view.physicalSize = const Size(890, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SshSyncApp());
    await tester.pumpAndSettle();
    navKey.currentState!.push(MaterialPageRoute<void>(builder: (_) => CredentialEditor(credential: app.store.get(id))));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export private key'));
    await tester.pumpAndSettle();
    expect(find.textContaining('The file is not protected.'), findsOneWidget);
    expect(files, isEmpty);
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
  }

  Finder export() => find.widgetWithText(FilledButton, 'Export');
  Finder field() => find.descendant(of: find.byType(AlertDialog), matching: find.byType(TextField));

  Future<void> end(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
  }

  testWidgets('an unlocked app still asks; wrong is refused, right saves the key', (tester) async {
    await start(tester);
    expect(find.text('Confirm it is you'), findsOneWidget);
    await tester.enterText(field(), 'not the passphrase');
    await tester.tap(export());
    await until(tester, () => find.text('That passphrase is wrong.').evaluate().isNotEmpty);
    expect(files, isEmpty);
    expect(tester.widget<TextField>(field()).controller!.text, isEmpty);

    await tester.enterText(field(), pass);
    await tester.tap(export());
    await until(tester, () => files.isNotEmpty);
    await tester.pumpAndSettle();
    expect(files.keys.single, 'id_ed25519.pem');
    final out = files.values.single;
    expect(out, endsWith('-----END OPENSSH PRIVATE KEY-----\n'));
    expect(Keys.import(out).publicLine, key.publicLine);
    expect(find.text('Private key saved.'), findsOneWidget);
    expect(secure.prompts, 0, reason: 'fingerprint unlock is off');

    // And asks again the next time.
    files.clear();
    await tester.tap(find.text('Export private key'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.text('Confirm it is you'), findsOneWidget);
    expect(files, isEmpty);
    // Nothing of the key was written into the app's own folder.
    for (final f in dir.listSync(recursive: true).whereType<File>()) {
      expect(latin1.decode(f.readAsBytesSync()), isNot(contains('PRIVATE KEY')), reason: f.path);
    }
    await end(tester);
  });

  testWidgets('cancelling exports nothing', (tester) async {
    await start(tester);
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(CredentialEditor), findsOneWidget);
    expect(files, isEmpty);
    await end(tester);
  });

  testWidgets('locking while the passphrase is being checked exports nothing', (tester) async {
    await start(tester);
    await tester.enterText(field(), pass);
    await tester.tap(export());
    await tester.pump();
    app.lock();
    await tester.pump();
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(files, isEmpty);
    expect(app.unlocked, isFalse);
    expect(find.text('Vault locked'), findsOneWidget);
    await end(tester);
  });

  testWidgets('with fingerprint unlock on, the fingerprint is enough', (tester) async {
    app.store.kvSet('biometric', '1');
    secure.answer = (state: BioRead.ok, key: base64.encode(app.vault.exportKey()));
    await start(tester);
    await until(tester, () => files.isNotEmpty);
    expect(secure.prompts, 1);
    expect(find.text('Confirm it is you'), findsNothing);
    expect(Keys.import(files.values.single).fingerprint, key.fingerprint);
    await end(tester);
  });

  for (final (name, answer) in [
    ('cancelled', (state: BioRead.failed, key: null)),
    ('reset by the phone', (state: BioRead.missing, key: null)),
    ('of another vault', (state: BioRead.ok, key: base64.encode(List.filled(32, 7)))),
  ]) {
    testWidgets('fingerprint $name: the passphrase is asked for, and nothing else changes', (tester) async {
      app.store.kvSet('biometric', '1');
      secure.answer = answer;
      await start(tester);
      await until(tester, () => find.text('Confirm it is you').evaluate().isNotEmpty);
      expect(files, isEmpty);
      expect(app.unlocked, isTrue);
      expect(app.biometricEnabled, isTrue);
      await end(tester);
    });
  }

  testWidgets('a key that had its own passphrase comes out as the same key, without it', (tester) async {
    await tester.runAsync(() async {
      final f = '${dir.path}/enc';
      final r = await Process.run('ssh-keygen', ['-q', '-t', 'ed25519', '-N', 'Own-Pass-1', '-C', 'x', '-f', f]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      final text = File(f).readAsStringSync();
      expect(Keys.needsPassphrase(text), isTrue);
      key = Keys.import(text, passphrase: 'Own-Pass-1');
      File(f).deleteSync();
    });
    app.store.update(id, {'private_key': key.privatePem, 'public_key': key.publicLine, 'key_fingerprint': key.fingerprint});
    await start(tester);
    await tester.enterText(field(), pass);
    await tester.tap(export());
    await until(tester, () => files.isNotEmpty);
    final out = files.values.single;
    expect(Keys.needsPassphrase(out), isFalse);
    expect(Keys.import(out).fingerprint, key.fingerprint);
    await tester.runAsync(() async {
      // OpenSSH reads it and finds the same public key.
      final f = File('${dir.path}/out.pem')..writeAsStringSync(out);
      await Process.run('chmod', ['600', f.path]);
      final r = await Process.run('ssh-keygen', ['-y', '-f', f.path]);
      expect('${r.stdout}', startsWith(key.publicLine.split(' ').take(2).join(' ')), reason: '${r.stderr}');
      f.deleteSync();
    });
    await end(tester);
  });
}
