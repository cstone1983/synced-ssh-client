// The Windows copy as it runs if its Pro features are separated: basic until
// a phone in the same vault has Pro. Runs on Linux with the gate switched on.
// The first test is the copy as it ships now, with everything free.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshsync/drive_auth.dart';
import 'package:sshsync/main.dart';
import 'package:sshsync/pro.dart';
import 'package:sshsync/services.dart';
import 'package:sshsync/ui/dialogs.dart';
import 'package:sshsync/ui/hosts.dart';
import 'package:sshsync/ui/pro.dart';
import 'package:sshsync/ui/settings.dart';
import 'package:sshsync/ui/sync.dart';
import 'package:sshsync_core/sshsync_core.dart';

import '../../packages/core/test/fake_drive.dart';

class _FakeAuth implements DriveAuth {
  @override
  Future<void> signIn() async {}
  @override
  Future<String> token({bool refresh = false}) async => 'good';
  @override
  Future<void> signOut() async {}
}

void main() {
  const pass = 'correct horse battery staple';
  final drive = FakeDrive();
  final dirs = <Directory>[];

  Entitlement bought(String product, DateTime at) =>
      Entitlement.fromPurchases([PurchaseRecord(product, PurchaseState.purchased)], at);

  /// A second install, as a separate app instance. Its gate is decided when
  /// it is made, so [windows] says which build it stands for.
  Future<App> device(String name, {required bool windows}) async {
    ProService.fromPhoneForTests = windows;
    final dir = Directory.systemTemp.createTempSync('sshsync_winpro_$name');
    dirs.add(dir);
    return App.start(DialogPrompts(navKey), directory: dir.path);
  }

  setUpAll(() {
    FlutterSecureStorage.setMockInitialValues({});
    SyncService.driveAuthForTests = _FakeAuth();
    SyncService.driveClientForTests = drive.client;
  });
  tearDown(() => ProService.fromPhoneForTests = null);
  tearDownAll(() {
    SyncService.driveAuthForTests = null;
    SyncService.driveClientForTests = null;
    for (final d in dirs) {
      d.deleteSync(recursive: true);
    }
  });

  testWidgets('as shipped now, everything is free and no screen asks for Pro', (tester) async {
    final pc = await tester.runAsync(() async {
      final a = await device('free', windows: false);
      await a.createVault(pass);
      return a;
    });
    App.i = pc!;
    for (final f in ProFeature.values) {
      expect(pc.pro.allows(f), isTrue);
    }
    tester.view.physicalSize = const Size(1280, 6000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final screen in <Widget>[const SettingsScreen(), const SyncScreen(), const HostEditor()]) {
      await tester.pumpWidget(MaterialApp(navigatorKey: navKey, home: screen));
      await tester.pump();
      expect(find.byType(ProBadge), findsNothing);
      expect(find.textContaining(RegExp(r'\bPro\b')), findsNothing, reason: '$screen');
    }
    await tester.pumpWidget(const SizedBox());
  });

  test('a PC that starts first gets Pro from the phone that joins it', () async {
    final pc = await device('pc', windows: true);
    await pc.createVault(pass);
    final host = pc.store.put(RecordType.host, {'nickname': 'nas', 'hostname': '10.0.0.2'});
    expect(pc.pro.isPro, isFalse);
    expect(pc.sync.allowed, isFalse);

    // It may connect, and leaves its vault there for the phone to join.
    await pc.sync.connectDrive('PC');
    expect(pc.sync.waitingForPro, isTrue);
    final later = pc.store.put(RecordType.host, {'nickname': 'later', 'hostname': '10.0.0.3'});
    expect(await pc.sync.syncNow(), isTrue);
    expect(pc.store.pendingCount, greaterThan(0), reason: 'no Pro, no uploads');

    final sk = (jsonDecode((await pc.sync.invite()).payload) as Map)['sk'] as String;
    ProService.enforceForTests = true;
    addTearDown(() => ProService.enforceForTests = null);
    final phone = await device('phone', windows: false);
    phone.store.kvSet('pro_entitlement', null);
    phone.pro.gate.update(bought(ProCatalog.subscriptionId, DateTime.now()));
    await phone.sync.joinDrive(sk, pass, 'Phone');
    expect(phone.store.get(host)!.str('nickname'), 'nas');
    expect(phone.store.get(later), isNull);
    expect(SharedPro.find(phone.store).pro, isTrue, reason: 'the phone tells the vault');

    // The PC notices on its next look and syncs from then on.
    expect(await pc.sync.syncNow(), isTrue);
    expect(pc.pro.isPro, isTrue);
    expect(pc.sync.waitingForPro, isFalse);
    expect(pc.store.pendingCount, 0);
    await phone.sync.syncNow();
    expect(phone.store.get(later)!.str('nickname'), 'later');

    // The subscription ends: the phone's record says so, the PC pauses.
    SharedPro.publish(phone.store, Entitlement.fromPurchases(const [], DateTime.now().add(const Duration(hours: 1))));
    await phone.sync.syncNow();
    await pc.sync.syncNow();
    await pumpEventQueue();
    expect(pc.pro.isPro, isFalse);
    expect(pc.sync.waitingForPro, isTrue);
    expect(pc.store.get(host), isNotNull, reason: 'nothing is deleted');
    phone.sync.onLock();
    pc.sync.onLock();
  });

  group('screens', () {
    late App pc;
    setUpAll(() async {
      pc = await device('screens', windows: true);
      await pc.createVault(pass);
    });

    Future<void> show(WidgetTester tester, Widget home) async {
      App.i = pc;
      tester.view.physicalSize = const Size(1280, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(navigatorKey: navKey, theme: null, home: home));
      await tester.pump();
    }

    testWidgets('Sync offers to connect without Pro', (tester) async {
      await show(tester, const SyncScreen());
      expect(find.text('Connect to server'), findsOneWidget);
      expect(find.text('Use Google Drive'), findsOneWidget);
    });

    testWidgets('the Pro screen says to buy it on Android, and shows no prices', (tester) async {
      await show(tester, const ProScreen(reason: ProFeature.splitView));
      expect(find.text('Split view comes with Pro'), findsOneWidget);
      expect(find.textContaining('bought in the Android app'), findsOneWidget);
      expect(find.text('Connect this PC'), findsOneWidget);
      for (final price in ProCatalog.fallbackPrices.values) {
        expect(find.text(price), findsNothing);
      }
    });

    testWidgets('port forwards are locked in the editor and left out of a session', (tester) async {
      final id = pc.store.put(RecordType.host, {
        'nickname': 'web',
        'hostname': 'example.invalid',
        'forwards': [
          {'kind': 'D', 'bind_host': '127.0.0.1', 'bind_port': 1080}
        ],
      });
      await show(tester, HostEditor(host: pc.store.get(id)));
      await tester.scrollUntilVisible(find.byType(ProBadge), 300, scrollable: find.byType(Scrollable).first);
      expect(find.text('Add forward'), findsNothing);
      expect(find.text('These are kept, but only run with Pro.'), findsOneWidget);
      await tester.ensureVisible(find.byType(ProBadge));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(ProBadge));
      await tester.pumpAndSettle();
      expect(find.text('Port forwards come with Pro'), findsOneWidget);
    });

    testWidgets('lifetime Pro in the vault unlocks everything', (tester) async {
      pc.store.put(RecordType.setting, {
        'key': SharedPro.settingKey,
        'value': {'product': ProCatalog.lifetimeId, 'checked': '2026-12-21T12:00:00Z'},
      });
      await show(tester, const ProScreen());
      pc.pro.readVault(pc.store);
      await tester.pump();
      expect(find.text('You have SSH Sync Pro'), findsOneWidget);
      for (final f in ProFeature.windows) {
        expect(pc.pro.allows(f), isTrue);
      }
    });
  });
}
