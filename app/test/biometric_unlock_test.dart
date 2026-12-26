// Fingerprint unlock stays on unless its key is gone for good, and when it
// is gone the app says why and offers to turn it on again.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshsync/main.dart';
import 'package:sshsync/platform.dart';
import 'package:sshsync/services.dart';
import 'package:sshsync/ui/dialogs.dart';

/// The phone's side: a key it holds, and what the prompt answers.
class _FakeSecure extends SecureStore {
  String? stored;
  BioRead answer = BioRead.ok;
  int prompts = 0;

  /// While set, a prompt whose answer has not come yet.
  Completer<BioRead>? pending;

  @override
  Future<bool> biometricsAvailable() async => true;
  @override
  Future<void> storeBiometricKey(String keyBase64) async => stored = keyBase64;
  @override
  Future<void> clearBiometricKey() async => stored = null;
  @override
  Future<({BioRead state, String? key})> readBiometricKey() async {
    prompts++;
    if (pending case final p?) {
      final state = await p.future;
      return (state: state, key: state == BioRead.ok ? stored : null);
    }
    if (answer != BioRead.ok) return (state: answer, key: null);
    return stored == null ? (state: BioRead.missing, key: null) : (state: BioRead.ok, key: stored);
  }
}

PlatformException _error(String message, [String details = '']) =>
    PlatformException(code: 'Exception encountered', message: message, details: details);

void main() {
  const pass = 'correct horse battery staple';
  late App app;
  late Directory dir;
  late _FakeSecure secure;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('sshsync_bio');
    App.secureForTests = secure = _FakeSecure();
    app = await App.start(DialogPrompts(navKey), directory: dir.path);
    await app.createVault(pass);
    await app.setBiometric(true);
    app.lock();
  });
  tearDown(() {
    App.secureForTests = null;
    dir.deleteSync(recursive: true);
  });

  group('What an error means', () {
    const why = 'Key mismatch after algorithm change (Invalid key, key type incompatible with cipher).';
    test('a key Android holds back for now is not lost', () {
      final e = _error(why, 'java.lang.Exception: $why\nCaused by: android.security.keystore.UserNotAuthenticatedException: User not authenticated');
      expect(bioReadError(e), BioRead.failed);
      expect(bioReadError(e).lost, isFalse);
    });
    test('a fingerprint was added', () {
      final e = _error(why, 'java.lang.Exception: $why\nCaused by: android.security.keystore.KeyPermanentlyInvalidatedException: Key permanently invalidated');
      expect(bioReadError(e), BioRead.changed);
    });
    test('the phone holds another key than the one it was sealed with', () {
      expect(bioReadError(_error('x', 'Caused by: javax.crypto.AEADBadTagException')), BioRead.missing);
    });
    test('the prompt was closed', () {
      expect(bioReadError(_error('Biometric authentication error [10]: Fingerprint operation canceled by user')), BioRead.cancelled);
    });
    test('anything else passes', () {
      expect(bioReadError(_error('BIOMETRIC_UNAVAILABLE: Biometric hardware temporarily unavailable')), BioRead.failed);
      expect(bioReadError(PlatformException(code: 'x')), BioRead.failed);
    });
  });

  for (final (state, result) in [(BioRead.failed, BioUnlock.failed), (BioRead.cancelled, BioUnlock.cancelled)]) {
    test('${state.name}: stays on, and the key is there the next time', () async {
      secure.answer = state;
      expect(await app.unlockWithBiometrics(), result);
      expect(app.biometricEnabled, isTrue);
      expect(app.biometricLost, isNull);
      secure.answer = BioRead.ok;
      expect(await app.unlockWithBiometrics(), BioUnlock.unlocked);
    });
  }

  for (final state in [BioRead.changed, BioRead.missing]) {
    test('${state.name}: goes off, and the reason is kept', () async {
      secure.answer = state;
      expect(await app.unlockWithBiometrics(), BioUnlock.reset);
      expect(app.biometricEnabled, isFalse);
      expect(app.biometricLost, state);
      expect(secure.stored, isNull);
    });
  }

  test('a key of another vault is not used', () async {
    secure.stored = base64.encode(List.filled(32, 7));
    expect(await app.unlockWithBiometrics(), BioUnlock.reset);
    expect(app.unlocked, isFalse);
    expect(app.biometricLost, BioRead.missing);
  });

  Future<void> show(WidgetTester tester) async {
    tester.view.physicalSize = const Size(890, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SshSyncApp());
    await tester.pumpAndSettle();
  }

  Future<void> phone(WidgetTester tester, List<AppLifecycleState> states) async {
    for (final s in states) {
      tester.binding.handleAppLifecycleStateChanged(s);
    }
    await tester.pumpAndSettle();
  }

  const away = [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused];
  const back = [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed];

  testWidgets('a refused key: says it is still on, and asks again after the phone was away', (tester) async {
    secure.answer = BioRead.failed;
    await show(tester);
    expect(secure.prompts, 1);
    expect(find.textContaining('still on'), findsOneWidget);
    // The prompt itself takes the focus and gives it back: no second prompt.
    await phone(tester, [AppLifecycleState.inactive, AppLifecycleState.resumed]);
    expect(secure.prompts, 1);
    secure.answer = BioRead.ok;
    await phone(tester, away);
    await phone(tester, back);
    expect(secure.prompts, 2);
    expect(app.unlocked, isTrue);
    app.lock();
    await tester.pumpAndSettle();
  });

  testWidgets('a prompt closed without an answer: the passphrase works at once, and so does another try', (tester) async {
    final never = Completer<BioRead>();
    secure.pending = never;
    await show(tester);
    expect(secure.prompts, 1);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Unlock')).onPressed, isNotNull);
    secure.pending = null;
    await tester.tap(find.text('Use fingerprint or face'));
    await tester.pumpAndSettle();
    expect(app.unlocked, isTrue);
    app.lock();
    await tester.pumpAndSettle();
  });

  testWidgets('the app opened again under the prompt: a finger that comes later still unlocks', (tester) async {
    final late = Completer<BioRead>();
    secure.pending = late;
    await show(tester);
    await phone(tester, [AppLifecycleState.inactive, AppLifecycleState.resumed]);
    await tester.pump(const Duration(seconds: 30));
    late.complete(BioRead.ok);
    await tester.pumpAndSettle();
    expect(secure.prompts, 1);
    expect(app.unlocked, isTrue);
    app.lock();
    await tester.pumpAndSettle();
  });

  testWidgets('the prompt was closed: noticed once the app has been back in front for a while', (tester) async {
    Object? result;
    orPromptClosed(Completer<int>().future).then<void>((v) {
      result = v;
    }, onError: (Object e) {
      result = e;
    });
    // Asked just as the app comes to the front: the prompt is still to open.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(minutes: 1));
    expect(result, isNull);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump(const Duration(minutes: 1));
    expect(result, isNull); // still open
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(seconds: 2));
    expect(result, isNull);
    await tester.pump(const Duration(seconds: 2));
    expect(result, isA<PromptClosed>());

    result = null;
    final answer = Completer<int>();
    orPromptClosed(answer.future).then<void>((v) {
      result = v;
    });
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(seconds: 1));
    answer.complete(7);
    await tester.pump();
    expect(result, 7);
  });

  testWidgets('started behind the lock screen: asks only once the app is in front', (tester) async {
    await phone(tester, away);
    await show(tester);
    expect(secure.prompts, 0);
    await phone(tester, back);
    expect(secure.prompts, 1);
    expect(app.unlocked, isTrue);
    app.lock();
    await tester.pumpAndSettle();
  });

  testWidgets('a lost key: says why, and offers to turn it on after the passphrase', (tester) async {
    secure.answer = BioRead.missing;
    await show(tester);
    expect(find.textContaining('no longer has its key'), findsOneWidget);
    expect(find.text('Use fingerprint or face'), findsNothing);
    await tester.enterText(find.byType(TextField), pass);
    await tester.tap(find.text('Unlock'));
    for (var i = 0; i < 200 && !app.unlocked; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.pumpAndSettle();
    expect(find.text('Turn fingerprint unlock on again?'), findsOneWidget);
    await tester.tap(find.text('Turn on'));
    await tester.pumpAndSettle();
    expect(app.biometricEnabled, isTrue);
    expect(app.biometricLost, isNull);
    expect(secure.stored, isNotNull);
    app.lock();
    await tester.pumpAndSettle();
  });
}
