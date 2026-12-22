// Temporary: repeats the swipe-away step to find out why it sometimes hangs.
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sshsync/main.dart' as app_main;

import 'deep_dive_test.dart' as dd;
import 'support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('swipe probe', (t) async {
    T = t;
    await Report.init('main');
    beginRun();
    try {
      await app_main.main();
      await settle(2000);
      await dd.onboarding();
      await dd.quickConnect();
      for (var i = 0; i < 12; i++) {
        note('round $i');
        await dd.backgroundAndReturn();
      }
    } finally {
      endRun();
      await Report.flush();
    }
  }, timeout: const Timeout(Duration(minutes: 30)));
}
