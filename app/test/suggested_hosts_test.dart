// Hosts suggested on the sync server: shown after a sync, in the vault only
// after a tap, and gone everywhere once dealt with.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshsync/main.dart';
import 'package:sshsync/services.dart';
import 'package:sshsync/theme.dart';
import 'package:sshsync/ui/dialogs.dart';
import 'package:sshsync/ui/hosts.dart';
import 'package:sshsync_core/sshsync_core.dart';

import '../../packages/core/test/fake_http_server.dart';

void main() {
  const pass = 'correct horse battery staple', url = 'https://sync.test';
  late FakeHttpServer server;
  final dirs = <Directory>[];
  final apps = <App>[];

  Future<App> device(String name) async {
    final dir = Directory.systemTemp.createTempSync('sshsync_suggest_$name');
    dirs.add(dir);
    final a = await App.start(DialogPrompts(navKey), directory: dir.path);
    apps.add(a);
    return a;
  }

  /// Syncs, and gives the list that is read after it time to arrive.
  Future<void> sync(App a) async {
    expect(await a.sync.syncNow(), isTrue, reason: a.sync.status?.error);
    await pumpEventQueue(times: 50);
  }

  Future<App> connected([String name = 'pc']) async {
    final a = await device(name);
    await a.createVault(pass);
    await a.sync.enroll(url, 'AAAAA-BBBBB', name);
    await sync(a);
    return a;
  }

  Future<App> joined(App first, String name) async {
    final sk = (await first.secure.read('sync_key'))!;
    final b = await device(name);
    await b.sync.joinExisting(url, 'CCCCC-DDDDD', sk, pass, name);
    await sync(b);
    return b;
  }

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    server = FakeHttpServer();
    SyncService.serverClientForTests = server.client;
  });
  tearDown(() {
    for (final a in apps) {
      a.sync.onLock();
    }
    apps.clear();
    SyncService.serverClientForTests = null;
  });
  tearDownAll(() {
    for (final d in dirs) {
      d.deleteSync(recursive: true);
    }
  });

  test('nothing enters the vault until it is added, then it syncs like any host', () async {
    final pc = await connected();
    server.suggest(1, 'NAS', '10.0.0.5', port: 2222, username: 'admin');
    await sync(pc);
    expect(pc.sync.suggestions.single.address, 'admin@10.0.0.5:2222');
    expect(pc.hosts, isEmpty);
    expect(pc.credentials, isEmpty);
    expect(pc.store.pendingCount, 0);

    final id = pc.addSuggestedHost(pc.sync.suggestions.single, const AskForPassword());
    expect(pc.sync.suggestions, isEmpty, reason: 'gone at once');
    final spec = ConnectSpec.fromHost(pc.store, pc.store.get(id)!);
    expect((spec.label, spec.host, spec.port, spec.username), ('NAS', '10.0.0.5', 2222, 'admin'));
    expect(spec.password, isNull);
    await sync(pc);
    expect(server.suggested, isEmpty, reason: 'and from the server');
    expect(server.store.allBlobs.any((b) => latin1.decode(b).contains('10.0.0.5')), isFalse);

    final phone = await joined(pc, 'phone');
    expect(phone.hosts.single.str('hostname'), '10.0.0.5');
  });

  test('a saved login with the same username is never given to it', () async {
    final pc = await connected();
    final saved = pc.store.put(RecordType.credential, {'label': 'root', 'username': 'root', 'password': 's3cret'});
    server.suggest(1, 'odd', '203.0.113.9', username: 'root');
    server.suggest(2, 'odd too', '203.0.113.10', username: 'root');
    server.suggest(3, 'no name', '203.0.113.11');
    await sync(pc);
    final hosts = [for (final s in pc.sync.suggestions) pc.store.get(pc.addSuggestedHost(s, const AskForPassword()))!];
    expect(ConnectSpec.fromHost(pc.store, hosts[0]).password, isNull);
    expect(hosts[0].str('credential_id'), isNot(saved));
    expect(hosts[1].str('credential_id'), hosts[0].str('credential_id'));
    expect(hosts[2].get<String>('credential_id'), isNull);
    expect(pc.credentials, hasLength(2));
  });

  test('dismissed on one device, gone from the other', () async {
    final pc = await connected();
    final phone = await joined(pc, 'phone');
    server.suggest(1, 'NAS', '10.0.0.5');
    await sync(pc);
    await sync(phone);
    expect(phone.sync.suggestions, hasLength(1));
    pc.sync.settleSuggestion(pc.sync.suggestions.single.id);
    await pumpEventQueue(times: 50);
    await sync(phone);
    expect(phone.sync.suggestions, isEmpty);
    expect(pc.hosts, isEmpty);
    expect(phone.hosts, isEmpty);
  });

  test('added on two devices before they sync: one host, no conflict', () async {
    final pc = await connected();
    final phone = await joined(pc, 'phone');
    server.suggest(1, 'NAS', '10.0.0.5', username: 'admin');
    await sync(pc);
    await sync(phone);
    final a = pc.addSuggestedHost(pc.sync.suggestions.single, const AskForPassword());
    final b = phone.addSuggestedHost(phone.sync.suggestions.single, const AskForPassword());
    expect(a, b);
    for (final d in [pc, phone, pc, phone]) {
      await sync(d);
    }
    for (final d in [pc, phone]) {
      expect(d.hosts, hasLength(1));
      expect(d.credentials, hasLength(1));
      expect(d.conflicts, isEmpty);
    }
  });

  test('offline: a tap counts at once and reaches the server later', () async {
    final pc = await connected();
    server.suggest(1, 'NAS', '10.0.0.5');
    server.suggest(2, 'web', '10.0.0.6');
    await sync(pc);
    server.store.offline = true;
    pc.sync.settleSuggestion(pc.sync.suggestions.first.id);
    await pumpEventQueue(times: 50);
    expect(pc.sync.suggestions.single.name, 'web');
    expect(server.suggested, hasLength(2));

    // Also after the vault was locked in between.
    pc.lock();
    expect(pc.sync.suggestions, isEmpty, reason: 'nothing shows while locked');
    server.store.offline = false;
    await pc.unlock(pass);
    await pc.sync.onUnlock();
    await sync(pc);
    expect(pc.sync.suggestions.single.name, 'web');
    expect(server.suggested.single['name'], 'web');
    await sync(pc);
    expect(pc.store.kvGet('suggestions_settled'), isNull, reason: 'forgotten once the server has');
  });

  test('added once, deleted by the user, and suggested again by a restored server', () async {
    final pc = await connected();
    final again = server.suggest(1, 'NAS', '10.0.0.5');
    await sync(pc);
    pc.store.delete(pc.addSuggestedHost(pc.sync.suggestions.single, const AskForPassword()));
    await sync(pc);
    await sync(pc);
    server.suggested.add(again);
    await sync(pc);
    pc.addSuggestedHost(pc.sync.suggestions.single, const AskForPassword());
    expect(pc.hosts, isEmpty, reason: 'it was deleted; no error either');
    expect(pc.sync.suggestions, isEmpty);
  });

  test('an older server has no list, and syncing goes on', () async {
    server.noSuggestions = true;
    final pc = await connected();
    pc.store.put(RecordType.host, {'nickname': 'x', 'hostname': '10.0.0.7'});
    await sync(pc);
    expect(pc.sync.status!.phase, SyncPhase.idle);
    expect(pc.sync.suggestions, isEmpty);
    expect(pc.store.pendingCount, 0);
  });

  test('a revoked device sees nothing', () async {
    final pc = await connected();
    final phone = await joined(pc, 'phone');
    await pc.sync.removeDevice(phone.sync.config['device_id'] as String);
    server.suggest(1, 'NAS', '10.0.0.5');
    expect(await phone.sync.syncNow(), isFalse);
    await pumpEventQueue(times: 50);
    expect(phone.sync.status!.phase, SyncPhase.revoked);
    expect(phone.sync.suggestions, isEmpty);
  });

  Future<App> withSuggestions(WidgetTester tester, void Function(App a) prepare) async {
    await tester.runAsync(() async {
      final a = await connected();
      prepare(a);
      await sync(a);
      App.i = a;
    });
    tester.view.physicalSize = const Size(700, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final app = App.i;
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navKey,
      theme: appTheme(true),
      home: Scaffold(body: ListenableBuilder(listenable: app, builder: (_, _) => HostsPane(onConnected: () {}))),
    ));
    return app;
  }

  /// Lets calls to the server finish that a tap started: they run in the
  /// test's own time, the app's timers and streams in real time.
  Future<void> calls(WidgetTester tester) async {
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 10));
      await tester.runAsync(() => pumpEventQueue(times: 5));
    }
  }

  Future<void> close(WidgetTester tester, App app) async {
    await calls(tester);
    app.sync.onLock();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
  }

  testWidgets('a named login is found here, shown with the address, and used only on Add', (tester) async {
    late String key;
    final app = await withSuggestions(tester, (a) {
      key = a.store.put(RecordType.credential, {'label': 'Homelab key', 'username': 'chris', 'password': 'pw', 'private_key': 'pem'});
      a.store.put(RecordType.credential, {'label': 'other', 'username': 'root', 'password': 'pw2'});
      server.suggest(1, 'NAS', '10.0.0.5', username: 'admin', login: 'homelab KEY');
    });
    expect(find.text('Homelab key (key and saved password)'), findsOneWidget);
    // The username that will really be used, and that it isn't the suggested one.
    expect(find.text('chris@10.0.0.5:22'), findsOneWidget);
    expect(find.text('This login signs in as chris, not as admin.'), findsOneWidget);
    expect(find.text('Its saved password goes to this address when you connect.'), findsOneWidget);

    await tester.tap(find.text('Add'));
    await tester.pump();
    expect(app.hosts.single.str('credential_id'), key);
    expect(app.sessions.sessions, isEmpty, reason: 'adding never connects');
    expect(app.store.list(RecordType.knownHost), isEmpty, reason: 'its host key still has to be confirmed');
    await close(tester, app);
    // The server hears that it was dealt with, and nothing about logins.
    expect(server.calls('DELETE /v1/suggested-hosts/'), greaterThan(0));
    expect(server.requests.where((r) => r.contains('suggested') && !RegExp(r'^(GET /v1/suggested-hosts|DELETE /v1/suggested-hosts/[0-9a-f-]{36})$').hasMatch(r)), isEmpty);
  });

  testWidgets('no match or several: Add waits until a login is picked', (tester) async {
    final app = await withSuggestions(tester, (a) {
      a.store.put(RecordType.credential, {'label': 'twin', 'username': 'one', 'password': 'x'});
      a.store.put(RecordType.credential, {'label': 'Twin', 'username': 'two', 'private_key': 'pem'});
      server.suggest(1, 'NAS', '10.0.0.5', login: 'gone');
      server.suggest(2, 'Web', '10.0.0.6', login: 'twin');
    });
    expect(find.text('No login here is called "gone".'), findsOneWidget);
    expect(find.text('Several logins here are called "twin".'), findsOneWidget);
    for (final b in tester.widgetList<ButtonStyleButton>(find.widgetWithText(FilledButton, 'Add'))) {
      expect(b.onPressed, isNull);
    }

    await tester.tap(find.text('Pick a login').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('No login yet'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Add').first);
    await tester.pump();
    expect(app.hosts.single.get<String>('credential_id'), isNull);

    await tester.tap(find.text('Pick a login'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('two · key'));
    await tester.pumpAndSettle();
    expect(find.text('two@10.0.0.6:22'), findsOneWidget);

    // The same entry, now with another address: the choice doesn't carry over.
    await calls(tester);
    server.suggested.single['hostname'] = '203.0.113.66';
    await tester.runAsync(() => sync(app));
    await calls(tester);
    expect(find.text('two@10.0.0.6:22'), findsNothing);
    expect(find.text('Pick a login'), findsOneWidget);
    expect(app.hosts, hasLength(1));
    await close(tester, app);
  });

  testWidgets('the card shows the whole address; Add and Dismiss work', (tester) async {
    const long = 'a-very-long-machine-name.with-a-long-subdomain.rack-12.lab.example.com';
    await tester.runAsync(() async {
      final a = await connected();
      a.store.put(RecordType.host, {'nickname': 'old nas', 'hostname': '10.0.0.5', 'port': 22});
      server.suggest(1, 'NAS', '10.0.0.5', username: 'admin');
      server.suggest(2, 'Lab', long, port: 2222, username: 'root');
      await sync(a);
      App.i = a;
    });
    final app = App.i;
    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navKey,
      theme: appTheme(true),
      home: Scaffold(body: ListenableBuilder(listenable: app, builder: (_, _) => HostsPane(onConnected: () {}))),
    ));
    expect(find.text('2 new hosts'), findsOneWidget);
    final address = tester.renderObject<RenderBox>(find.text('root@$long:2222'));
    expect(tester.widget<Text>(find.text('root@$long:2222')).overflow, isNull);
    expect(address.size.height, greaterThan(20), reason: 'wraps instead of being cut');
    expect(find.text('You already have this address, as "old nas".'), findsOneWidget);

    await tester.tap(find.text('Dismiss').first);
    await tester.pump();
    expect(find.text('1 new host'), findsOneWidget);
    expect(app.hosts, hasLength(1));

    await tester.tap(find.text('Add'));
    await tester.pump();
    expect(find.byType(SuggestedHosts), findsNothing);
    expect(app.hosts.map((h) => h.str('hostname')), contains(long));
    await tester.pump(const Duration(milliseconds: 500));
    tester.view.physicalSize = const Size(1000, 780); // the test font is wide
    await tester.pump();
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    expect(find.byType(HostEditor), findsOneWidget);
    await tester.runAsync(() => pumpEventQueue(times: 50));
    app.sync.onLock();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
  });
}
