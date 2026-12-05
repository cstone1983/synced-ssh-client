// The Play build with Pro switched on (STORE=play, PRO_ENFORCE=true), the
// way testers will get it once Pro is sold. The emulator image has no Play
// Store, so billing is unreachable: that is the state checked here, along
// with which features stay free.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sshsync/main.dart' as app_main;
import 'package:sshsync/pro.dart';

import 'support.dart';

const pass = 'Pro-Gate-Pass-2026';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('pro gating', (t) async {
    T = t;
    await Report.init('pro');
    beginRun();
    try {
      await app_main.main();
      await settle(2000);
      await proChecks();
    } finally {
      endRun();
      await Report.flush();
    }
  }, timeout: const Timeout(Duration(minutes: 20)));
}

Future<void> proChecks() async {
  await step('Pro (Play build)', 'This build sells Pro', () async {
    check(ProService.sells, 'the build was not made as the Play build with Pro on');
    await waitFor(find.text('Create your vault'), timeout: const Duration(seconds: 60));
  });

  const ready = ['This build sells Pro'];

  await step('Pro (Play build)', 'Joining another device\'s vault leads to Pro', () async {
    await tap(find.text('I already have a vault on another device'));
    await waitFor(find.text('SSH Sync Pro'));
    await waitFor(find.text('Sync your devices with Pro'));
    await shot('pro screen from onboarding');
    await back();
    await waitFor(find.text('Create your vault'));
  }, needs: ready);

  await step('Pro (Play build)', 'Create a vault in the Play build', () async {
    await enterField('Master passphrase', pass);
    await enterField('Repeat passphrase', pass);
    await tap(find.text('I understand it cannot be recovered'));
    await tap(find.widgetWithText(FilledButton, 'Create vault'), settleMs: 300);
    await waitFor(find.text('Hosts'), timeout: const Duration(seconds: 60));
  }, needs: ready);

  const vault = ['Create a vault in the Play build'];

  await step('Pro (Play build)', 'Sync tab is locked and explains why', () async {
    await nav('Sync');
    await waitFor(find.text('Sync is part of SSH Sync Pro'));
    check(find.text('Connect to server').evaluate().isEmpty, 'a free user can still open "Connect to server"');
    await shot('sync locked');
    await tap(find.text('See Pro'));
    await waitFor(find.text('Sync your devices with Pro'));
    for (final plan in ['Monthly', 'Yearly', 'Lifetime']) {
      check(find.text(plan).evaluate().isNotEmpty, 'plan $plan not listed');
    }
    final button = find.ancestor(of: find.textContaining('Continue with'), matching: find.byType(FilledButton));
    check(T.widget<FilledButton>(button).onPressed == null, 'the buy button works with Google Play unreachable');
    final unreachable = find.text('Google Play isn\'t reachable right now.').evaluate().isNotEmpty;
    note('without the Play Store the Pro screen ${unreachable ? 'says Google Play isn\'t reachable' : 'gives no reason the button is off'}');
    check(unreachable, 'the buy button is greyed out with no reason given');
    await shot('pro screen without play');
    await back();
  }, needs: vault);

  await step('Pro (Play build)', 'Settings offers Pro', () async {
    await nav('Hosts');
    await tap(tip('Settings'));
    await waitFor(find.text('Terminal font size'));
    await T.scrollUntilVisible(find.text('Get SSH Sync Pro'), 300, scrollable: find.byType(Scrollable).first);
    await shot('settings pro row');
    await back();
  }, needs: vault);

  await step('Pro (Play build)', 'Hosts and the terminal stay free', () async {
    await nav('Hosts');
    await enterField('Quick connect', '$sshUser@$runner:$sshPort');
    await tap(tip('Connect'), settleMs: 300);
    final s = current!;
    for (var i = 0; i < 100 && find.text('Trust and connect').evaluate().isEmpty; i++) {
      await T.pump(const Duration(milliseconds: 150));
    }
    await tap(find.text('Trust and connect'));
    await waitFor(find.textContaining('Password for'), timeout: const Duration(seconds: 25));
    await enter(find.descendant(of: find.byType(Dialog), matching: find.byType(TextField)), sshPassword);
    await tap(find.descendant(of: find.byType(Dialog), matching: find.text('Connect')));
    await waitConnected(s);
    for (var i = 0; i < 8; i++) {
      final w = await focusedWindow();
      if (w.contains('permissioncontroller') || w.contains('GrantPermissions')) {
        if (!await sysTap('Allow')) {
          await adbShell('pm grant dev.sshsync.sshsync android.permission.POST_NOTIFICATIONS');
          await adbShell('input keyevent KEYCODE_BACK');
        }
        break;
      }
      await settle(500);
    }
    final out = await run(s, 'echo FREE-TERMINAL-OK');
    check(out.contains('FREE-TERMINAL-OK'), 'the terminal did not work in the Play build');
    await shot('free terminal');
    app.sessions.closeAll();
    await settle(500);
  }, needs: vault);
}
