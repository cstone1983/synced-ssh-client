import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshsync/main.dart';
import 'package:sshsync/platform.dart';
import 'package:sshsync/services.dart';
import 'package:sshsync/ui/dialogs.dart';

void main() {
  late Directory dir;
  setUpAll(() async {
    FlutterSecureStorage.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('sshsync_secure_');
    await App.start(DialogPrompts(navKey), directory: dir.path);
  });
  tearDownAll(() => dir.deleteSync(recursive: true));

  testWidgets('screenshots and recording are blocked only when the setting is on', (tester) async {
    final app = App.i;
    await tester.pumpWidget(const SshSyncApp());
    await tester.pump();
    expect(Native.lastSecure, isFalse, reason: 'first run, no vault yet');

    await tester.runAsync(() => app.createVault('correct horse battery staple'));
    await tester.pumpAndSettle();
    // The main screen keeps the vault and sync tabs built in the background;
    // they must not block screenshots on every tab.
    expect(app.unlocked, isTrue);
    expect(Native.lastSecure, isFalse);

    app.setSetting('secure_everywhere', true);
    await tester.pumpAndSettle();
    expect(Native.lastSecure, isTrue);

    app.lock();
    await tester.pumpAndSettle();
    expect(Native.lastSecure, isTrue, reason: 'the setting holds while locked');

    app.setSetting('secure_everywhere', false);
    await tester.pumpAndSettle();
    expect(Native.lastSecure, isFalse);
    expect(blockScreenshots(app), isFalse);
  });
}
