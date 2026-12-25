// The Sync page's list of devices.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshsync/main.dart';
import 'package:sshsync/services.dart';
import 'package:sshsync/ui/dialogs.dart';
import 'package:sshsync/ui/sync.dart';

import '../../packages/core/test/fake_http_server.dart';

void main() {
  testWidgets('a device list that failed is asked for again after the next sync', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final server = FakeHttpServer();
    SyncService.serverClientForTests = server.client;
    final dir = Directory.systemTemp.createTempSync('sshsync_devices');
    late App app;
    addTearDown(() {
      app.sync.onLock();
      SyncService.serverClientForTests = null;
      dir.deleteSync(recursive: true);
    });
    tester.view.physicalSize = const Size(500, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Future<void> settle() async {
      await tester.runAsync(() => pumpEventQueue(times: 50));
      await tester.pump();
    }

    await tester.runAsync(() async {
      app = await App.start(DialogPrompts(navKey), directory: dir.path);
      await app.createVault('correct horse battery staple');
      await app.sync.enroll('https://sync.test', 'AAAAA-BBBBB', 'phone');
      expect(await app.sync.syncNow(), isTrue);
    });
    server.store.offline = true;
    await tester.pumpWidget(MaterialApp(navigatorKey: navKey, home: const SyncScreen()));
    await settle();
    expect(find.textContaining('The device list needs the server'), findsOneWidget);

    server.store.offline = false;
    await tester.runAsync(() async => expect(await app.sync.syncNow(), isTrue));
    await settle();
    await settle();
    expect(find.textContaining('name of device-1'), findsOneWidget);
    expect(find.textContaining('The device list needs the server'), findsNothing);

    // A list that is there stays: not asked for on every sync.
    final asked = server.calls('GET /v1/devices');
    await tester.runAsync(() async => expect(await app.sync.syncNow(), isTrue));
    await settle();
    expect(server.calls('GET /v1/devices'), asked);
    await tester.pumpWidget(const SizedBox());
  });
}
