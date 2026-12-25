// The emulator deep dive: drives the real app the way a tester would, against
// throwaway servers on the CI runner (tests/emulator/start_servers.sh).
//
// Every step is recorded with screenshots. A failing step does not stop the
// run; steps that depend on it are skipped. The workflow turns the report
// into the job summary and decides pass or fail.

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sshsync/main.dart' as app_main;
import 'package:sshsync/ui/terminal.dart';
import 'package:sshsync/ui/vault.dart';
import 'package:sshsync_core/sshsync_core.dart';
import 'package:xterm/xterm.dart';

import 'support.dart';

const firstPass = 'Deep-Dive-Pass-2026';
const secondPass = 'Changed-Pass-2026!';
String master = firstPass;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('deep dive', (t) async {
    T = t;
    await Report.init('main');
    beginRun();
    try {
      await app_main.main();
      await settle(2000);
      await onboarding();
      await quickConnect();
      await hostsAndCredentials();
      await terminalAndKeys();
      await paste();
      await tabsAndLock();
      await connectErrors();
      await tmuxAndReconnect();
      await keys();
      await jumpAndForward();
      await screenAndSettings();
      await syncDeepDive();
      await backgroundAndReturn();
    } finally {
      endRun();
      await Report.flush();
    }
  }, timeout: const Timeout(Duration(minutes: 100)));
}

// ---------------------------------------------------------------- helpers

Finder inDialog(String label) => find.descendant(of: find.byType(Dialog), matching: find.text(label));
Finder keyCap(String label) => find.byWidgetPredicate((w) => w is KeyCap && w.label == label);

/// The keys row scrolls and builds only the keys near the screen, so a key
/// far along the row exists only once the row is scrolled to it, the way a
/// person would swipe the row.
Future<bool> revealKey(String label) async {
  if (keyCap(label).hitTestable().evaluate().isNotEmpty) return true;
  final row = find.descendant(of: find.byType(ExtraKeys), matching: find.byType(Scrollable));
  if (row.evaluate().isEmpty) return false;
  for (final delta in [120.0, -120.0]) {
    try {
      await T.scrollUntilVisible(keyCap(label).hitTestable(), delta, scrollable: row.first, maxScrolls: 15);
      await pump();
      if (keyCap(label).hitTestable().evaluate().isNotEmpty) return true;
    } catch (_) {}
  }
  return keyCap(label).hitTestable().evaluate().isNotEmpty;
}

/// Top level, so the worker isolate gets only the key and the passphrase.
Future<KeyInfo> importInIsolate(String pem, String pass) => Isolate.run(() => Keys.import(pem, passphrase: pass));

Future<void> pressKey(String label, {int settleMs = 250}) async {
  await revealKey(label);
  await tap(keyCap(label), settleMs: settleMs);
}

/// Gets the shell back to its prompt, whatever the step before left running.
Future<void> freshPrompt(TerminalSession s) async {
  Terms.of(s).send('\x03');
  await pump(const Duration(milliseconds: 300));
  try {
    await run(s, 'true', timeout: const Duration(seconds: 8));
  } catch (_) {
    Terms.of(s).send('\x03\x04');
    await settle(800);
    Terms.of(s).send('\x03');
    await run(s, 'true', timeout: const Duration(seconds: 8));
  }
}

Future<void> tapDialog(String label, {int settleMs = 600}) => tap(inDialog(label), settleMs: settleMs);

Future<void> pickDropdown(String label, String item) async {
  final dd = find.ancestor(of: find.text(label), matching: find.byWidgetPredicate((w) => w is DropdownButtonFormField));
  await waitFor(dd, what: 'the "$label" list');
  await tap(dd.first, settleMs: 700);
  await waitFor(find.text(item), what: '"$item" in the "$label" list');
  await tap(find.text(item).last, settleMs: 700);
}

/// Answers the password prompt, if it comes.
Future<bool> answerPassword(String password, {Duration timeout = const Duration(seconds: 25)}) async {
  final end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    if (find.textContaining('Password for').evaluate().isNotEmpty) {
      await enter(find.descendant(of: find.byType(Dialog), matching: find.byType(TextField)), password);
      await tapDialog('Connect');
      return true;
    }
    await pump(const Duration(milliseconds: 150));
  }
  return false;
}

/// Trusts a first-time host key, if asked.
Future<bool> trustIfAsked({Duration timeout = const Duration(seconds: 25)}) async {
  final end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    if (inDialog('Trust and connect').evaluate().isNotEmpty) {
      await shot('trust this host');
      await tapDialog('Trust and connect');
      return true;
    }
    if (current?.state == SessionState.connected) return false;
    await pump(const Duration(milliseconds: 150));
  }
  return false;
}

/// Grants the notification permission the first session asks for, the way
/// a person taps Allow, and records what was shown.
Future<void> allowNotificationsIfAsked() async {
  for (var i = 0; i < 12; i++) {
    final w = await focusedWindow();
    if (w.contains('permissioncontroller') || w.contains('GrantPermissions')) {
      await sysShot('notification permission prompt');
      note('Android asked for notification permission at the first connection (needed for the "sessions active" notification).');
      var ok = false;
      Map<String, dynamic> last = const {};
      for (var k = 0; k < 3 && !ok; k++) {
        last = await control('/ui/tap', method: 'POST', body: 'Allow');
        ok = last['tapped'] == true;
        if (!ok) await sleep(1000);
      }
      if (!ok) {
        final seen = (last['texts'] as List?)?.take(12).join(' | ') ?? '';
        await adbShell('pm grant dev.sshsync.sshsync.dev android.permission.POST_NOTIFICATIONS');
        note('Could not tap Allow through uiautomator (it saw: $seen); granted the permission with pm instead.');
      }
      // Make sure the dialog is gone and the app has focus again: with a
      // system window in front the app can't read the clipboard.
      var back = '';
      for (var k = 0; k < 10; k++) {
        await sleep(700);
        back = await focusedWindow();
        if (!back.contains('permissioncontroller') && !back.contains('GrantPermissions')) break;
        if (k == 3 || k == 7) await adbShell('input keyevent KEYCODE_BACK');
      }
      if (back.contains('permissioncontroller') || back.contains('GrantPermissions')) {
        note('the notification permission dialog would not go away: ${back.replaceAll(RegExp(r'\s+'), ' ')}');
      }
      await settle(800);
      return;
    }
    await settle(500);
  }
}

Future<void> openSettings() async {
  final wide = find.byType(NavigationRail).evaluate().isNotEmpty;
  if (wide) {
    await tap(find.descendant(of: find.byType(NavigationRail), matching: find.text('Settings')));
  } else {
    await nav('Hosts');
    await tap(tip('Settings'));
  }
  await waitFor(find.text('Terminal font size'));
}

Future<void> unlock(String pass) async {
  await enterField('Master passphrase', pass);
  await tap(find.widgetWithText(FilledButton, 'Unlock'), settleMs: 1500);
}

Future<void> waitUnlocked() => waitUntil(() => app.unlocked, 'the vault to unlock', timeout: const Duration(seconds: 40));

Future<TerminalSession> connectHost(String nickname, {bool newTab = false}) async {
  await nav('Hosts');
  await clearSnacks();
  final before = app.sessions.sessions.length;
  if (newTab) {
    final tile = find.ancestor(of: find.text(nickname), matching: find.byType(InkWell)).first;
    await tap(find.descendant(of: tile, matching: tip('More')));
    await tapText('Connect in new tab');
  } else {
    await tap(find.text(nickname));
  }
  await waitUntil(() => app.sessions.sessions.isNotEmpty, 'a session to open');
  if (newTab || app.sessions.sessions.length > before) {
    await waitUntil(() => app.sessions.sessions.length > before, 'a new session');
  }
  return current!;
}

Rec? hostNamed(String nickname) {
  for (final h in app.hosts) {
    if (h.str('nickname') == nickname) return h;
  }
  return null;
}

Future<void> closeAllSessions() async {
  app.sessions.closeAll();
  await settle(600);
}

/// Text of the SelectableText right under a label (the Add device page).
String valueUnder(String label) {
  final col = find.ancestor(of: find.text(label), matching: find.byType(Column)).first;
  final sel = find.descendant(of: col, matching: find.byType(SelectableText));
  return (sel.evaluate().first.widget as SelectableText).data ?? '';
}

String syncTitle() {
  for (final t in ['Up to date', 'Syncing…', 'Offline', 'Sync problem', 'This device was revoked', 'Sync is off']) {
    if (find.text(t).evaluate().isNotEmpty) return t;
  }
  return '?';
}

Future<void> syncNowUi() async {
  final b = find.widgetWithText(FilledButton, 'Sync now');
  await tap(b, settleMs: 300);
  await waitUntil(() => app.sync.status?.phase != SyncPhase.syncing, 'sync to finish', timeout: const Duration(seconds: 40));
  await settle(600);
}

// ---------------------------------------------------------------- 1. onboarding

Future<void> onboarding() async {
  await step('Onboarding', 'First start shows "Create your vault"', () async {
    await waitFor(find.text('Create your vault'), timeout: const Duration(seconds: 60));
    await shot('create your vault');
  });

  await step('Onboarding', 'Passphrase rules are explained', () async {
    await enterField('Master passphrase', 'short');
    await waitFor(find.text('Too short or weak'));
    await tap(find.widgetWithText(FilledButton, 'Create vault'));
    await waitFor(find.text('Use at least 12 characters.'));
    await enterField('Master passphrase', firstPass);
    await enterField('Repeat passphrase', '$firstPass-typo');
    await tap(find.widgetWithText(FilledButton, 'Create vault'));
    await waitFor(find.text('The two passphrases do not match.'));
    await enterField('Repeat passphrase', firstPass);
    await tap(find.widgetWithText(FilledButton, 'Create vault'));
    await waitFor(find.text('Please confirm you understand the warning.'));
    final strength = ['Fair', 'Good', 'Strong'].firstWhere((s) => find.text(s).evaluate().isNotEmpty, orElse: () => '?');
    note('strength shown for a 19-character passphrase: $strength');
    await shot('passphrase checks');
  }, needs: ['First start shows "Create your vault"']);

  await step('Onboarding', 'Create the vault', () async {
    await tap(find.text('I understand it cannot be recovered'));
    final sw = Stopwatch()..start();
    await tap(find.widgetWithText(FilledButton, 'Create vault'), settleMs: 200);
    await waitFor(find.text('Hosts'), timeout: const Duration(seconds: 60));
    note('creating the vault took ${sw.elapsedMilliseconds} ms (key derivation)');
    check(app.unlocked, 'vault is not unlocked after creating it');
    await settle(800);
    await shot('empty hosts list');
  }, needs: ['First start shows "Create your vault"']);
}

// ---------------------------------------------------------------- 2. quick connect

Future<void> quickConnect() async {
  const ready = ['Create the vault'];
  await step('Quick connect', 'A malformed address is explained', () async {
    await enterField('Quick connect', 'tester@');
    await tap(tip('Connect'));
    await waitSnack('Type it as user@host or user@host:port');
    await shot('quick connect format hint');
    await clearSnacks();
  }, needs: ready);

  await step('Quick connect', 'First connection: trust host key, wrong then right password', () async {
    await enterField('Quick connect', '$sshUser@$runner:$sshPort');
    await tap(tip('Connect'), settleMs: 300);
    final s = current!;
    check(await trustIfAsked(), 'no "Trust this host?" question on a first connection');
    check(await answerPassword('not-the-password'), 'no password prompt');
    await waitFor(find.text('That password was not accepted. Try again.'), timeout: const Duration(seconds: 25));
    await shot('password retry');
    await enter(find.descendant(of: find.byType(Dialog), matching: find.byType(TextField)), sshPassword);
    await tapDialog('Connect');
    await waitConnected(s);
    await allowNotificationsIfAsked();
    final who = await run(s, 'whoami; cat /etc/marker');
    check(who.contains('tester') && who.contains('OUTER'), 'unexpected login output: $who');
    await shot('quick connect terminal');
  }, needs: ready);

  await step('Quick connect', '"Save this host" from the snack bar', () async {
    final save = find.text('Save this host');
    if (save.evaluate().isEmpty) {
      note('The "Save this host" action had already gone (it shows for 12 s); saving was not tried.');
      throw Check('the "Save this host" action was gone before the test could press it (it shows for 12 s, about the time a first login takes)');
    }
    await tap(save);
    await waitUntil(() => hostNamed(runner) != null, 'the quick-connect host to be saved');
  }, needs: ['First connection: trust host key, wrong then right password']);

  await step('Quick connect', 'Close the tab asks first', () async {
    await nav('Sessions');
    final s = current!;
    await tap(tip('Close ${s.title}'));
    await waitFor(text('Close session?'));
    await shot('close session question');
    await tapDialog('Disconnect');
    await waitUntil(() => app.sessions.sessions.isEmpty, 'the session to close');
  }, needs: ['First connection: trust host key, wrong then right password']);
}

// ---------------------------------------------------------------- 3. hosts and credentials

Future<void> hostsAndCredentials() async {
  const ready = ['Create the vault'];
  await step('Vault', 'Add a password credential', () async {
    await nav('Vault');
    await tap(find.widgetWithText(FloatingActionButton, 'Credential'));
    await waitFor(find.text('New credential'));
    await enterField('Label', 'CI password');
    await enterField('Username', sshUser);
    await enterField('Password (optional)', sshPassword);
    await shot('new credential');
    await tap(find.widgetWithText(FilledButton, 'Save'));
    await waitFor(find.text('CI password'));
    await shot('vault list');
  }, needs: ready);

  await step('Hosts', 'Add a host with the editor', () async {
    await nav('Hosts');
    await tap(tip('New host'));
    await waitFor(find.text('New host'));
    await tap(find.widgetWithText(FilledButton, 'Save'));
    await waitFor(find.text('Enter a hostname or IP address.'));
    await enterField('Nickname', 'Test box');
    await enterField('Hostname or IP', runner);
    await enterField('Port', '70000');
    await tap(find.widgetWithText(FilledButton, 'Save'));
    await waitFor(find.text('Port must be between 1 and 65535.'));
    await enterField('Port', '$sshPort');
    await pickDropdown('Credential', 'CI password  ·  $sshUser');
    await enterField('Tags', 'ci, emulator');
    await shot('host editor filled');
    await tap(find.widgetWithText(FilledButton, 'Save'));
    await waitFor(find.text('Test box'));
    check(hostNamed('Test box')?.integer('port') == sshPort, 'saved port is wrong');
    await shot('hosts list with Test box');
  }, needs: ['Add a password credential']);

  await step('Hosts', 'Search, duplicate and delete', () async {
    final search = find.ancestor(of: find.text('Search hosts, tags, users'), matching: find.byType(TextField)).first;
    await enter(search, 'emulator');
    await waitFor(find.text('Test box'));
    await enter(search, 'zzz-nothing');
    await waitFor(find.textContaining('Nothing matches'));
    await tap(tip('Clear'));
    final tile = find.ancestor(of: find.text('Test box'), matching: find.byType(InkWell)).first;
    await tap(find.descendant(of: tile, matching: tip('More')));
    await tapText('Duplicate');
    await settle(800);
    final copies = app.hosts.where((h) => h.str('nickname').startsWith('Test box')).toList();
    check(copies.length == 2, 'duplicate made ${copies.length - 1} copies');
    final copy = copies.firstWhere((h) => h.str('nickname') != 'Test box');
    await shot('after duplicate');
    final copyTile = find.ancestor(of: find.text(copy.str('nickname')), matching: find.byType(InkWell)).first;
    await tap(find.descendant(of: copyTile, matching: tip('More')));
    await tapText('Delete');
    await waitFor(find.textContaining('Delete '));
    await tapDialog('Delete');
    await waitUntil(() => app.hosts.where((h) => h.str('nickname').startsWith('Test box')).length == 1, 'the copy to be deleted');
    // The quick-connect host saved earlier is not needed any more.
    final quick = hostNamed(runner);
    if (quick != null) app.store.delete(quick.id);
  }, needs: ['Add a host with the editor']);

  await step('Hosts', 'Connect the saved host (password from the vault)', () async {
    final s = await connectHost('Test box');
    await waitConnected(s);
    check(find.textContaining('Password for').evaluate().isEmpty, 'asked for a password although the credential has one');
    final out = await run(s, 'echo HELLO-\$((40+2))');
    check(out.contains('HELLO-42'), 'command output missing: $out');
    await shot('saved host terminal');
  }, needs: ['Add a host with the editor']);
}

// ---------------------------------------------------------------- 4. terminal and keys row

/// Records what the keys row sends to the server, on top of sending it.
final sent = <String>[];

Future<void> terminalAndKeys() async {
  const ready = ['Connect the saved host (password from the vault)'];
  TerminalSession s() => current!;

  Future<void> key(String label, {int settleMs = 250}) => pressKey(label, settleMs: settleMs);

  await step('Keys row', 'Every key is on screen and big enough to hit', () async {
    await nav('Sessions');
    final t = term(s());
    final send = t.output;
    t.output = (d) {
      sent.add(d);
      send(d);
    };
    // What shows without swiping, then every key, swiping the row as needed.
    final all = ['Paste', 'Esc', 'Ctrl', 'Alt', 'Tab', '^C', '/', '|', '~', '-', 'Home', 'End', 'PgUp', 'PgDn', '←', '↑', '↓', '→'];
    final first = [for (final k in all) if (keyCap(k).hitTestable().evaluate().isNotEmpty) k];
    note('without swiping the keys row shows: ${first.join(' ')} (screen ${T.view.physicalSize.width ~/ T.view.devicePixelRatio} dp wide)');
    for (final k in ['Paste', '←', '↑', '↓', '→']) {
      check(first.contains(k), 'key $k is not on screen without swiping the row');
    }
    final missing = <String>[];
    for (final k in all) {
      if (!await revealKey(k)) missing.add(k);
    }
    check(missing.isEmpty, 'keys not found even after swiping the row: ${missing.join(' ')}');
    await revealKey('Paste');
    for (final k in ['←', '↑', '↓', '→', 'Ctrl', 'Esc']) {
      final size = T.getSize(keyCap(k));
      if (size.height < 44 || size.width < 40) note('key $k is ${size.width.round()}x${size.height.round()} dp (under 44 dp is hard to hit)');
    }
    await shot('keys row');
  }, needs: ready);

  await step('Keys row', '^C stops a running command', () async {
    await freshPrompt(s());
    await typeLine(s(), 'sleep 300');
    await settle(600);
    await key('^C');
    final out = await run(s(), 'echo AFTER-CTRL-C');
    check(out.contains('AFTER-CTRL-C'), 'the shell did not come back after ^C');
  }, needs: ready);

  await step('Keys row', 'Sticky Ctrl, then a letter (Ctrl+L clears)', () async {
    await freshPrompt(s());
    await typeLine(s(), 'echo BEFORE-CLEAR');
    await waitScreen(s(), 'BEFORE-CLEAR');
    await key('Ctrl');
    check(term(s()).ctrl.value, 'Ctrl did not stay armed');
    await shot('ctrl armed');
    await type(s(), 'l');
    await settle(800);
    check(!term(s()).ctrl.value, 'Ctrl stayed armed after one key');
    final visible = screen(s()).split('\n').where((l) => l.contains('BEFORE-CLEAR')).length;
    check(visible <= 1, 'Ctrl+L did not clear the screen');
  }, needs: ready);

  await step('Keys row', 'Tab completes, ↑ recalls the last command', () async {
    await freshPrompt(s());
    await run(s(), 'mkdir -p ~/deepdive-completion-dir');
    await type(s(), 'cd ~/deepdive-compl');
    await key('Tab', settleMs: 800);
    await waitScreen(s(), 'deepdive-completion-dir/', what: 'Tab completion of ~/deepdive-compl');
    await enterKey(s());
    await run(s(), 'cd ~; echo UP-ARROW-\$((1+1))');
    await key('↑', settleMs: 600);
    await enterKey(s());
    await waitUntil(() => count(screen(s()), 'UP-ARROW-2') >= 2, 'the recalled command to run again');
  }, needs: ready);

  await step('Keys row', 'Ctrl and Alt with arrows send the right codes', () async {
    await freshPrompt(s());
    // cat -v shows what the keys row sends, as the server receives it.
    await typeLine(s(), 'cat -v');
    await settle(600);
    sent.clear();
    await key('Alt');
    await key('←');
    await key('Ctrl');
    await key('→');
    await key('Ctrl');
    await key('Alt');
    await key('↑');
    await key('PgUp');
    await key('Home');
    await enterKey(s());
    await settle(800);
    final codes = sent.join().replaceAll('\x1b', '^[');
    note('keys row sent: $codes');
    final want = ['^[[1;3D', '^[[1;5C', '^[[1;7A', '^[[5~'];
    for (final w in want) {
      check(codes.contains(w), 'expected $w for the key; sent $codes');
    }
    final shown = screen(s());
    check(shown.contains('^[[1;3D') && shown.contains('^[[1;5C'), 'the server did not receive the modified arrows: ${tail(s())}');
    await shot('cat -v of modified keys');
    term(s()).send('\x03');
    await settle(500);
  }, needs: ready);

  await step('Keys row', 'Holding an arrow repeats it', () async {
    await freshPrompt(s());
    await typeLine(s(), 'cat -v');
    await settle(600);
    sent.clear();
    final g = await T.startGesture(T.getCenter(keyCap('←')));
    await settle(1500);
    await g.up();
    await settle(400);
    final presses = count(sent.join(), '\x1b[D') + count(sent.join(), '\x1bOD');
    note('holding ← for 1.5 s sent $presses presses');
    check(presses >= 10, 'holding ← sent only $presses presses in 1.5 s');
    sent.clear();
    await key('Alt');
    final g2 = await T.startGesture(T.getCenter(keyCap('→')));
    await settle(1000);
    await g2.up();
    await settle(300);
    final alt = count(sent.join(), '\x1b[1;3C');
    final plain = count(sent.join(), '\x1b[C') + count(sent.join(), '\x1bOC');
    note('holding Alt+→ for 1 s sent $alt Alt+→ and $plain plain →');
    check(alt >= 5 && plain == 0, 'Alt did not stay on for the whole repeat ($alt with Alt, $plain without)');
    await enterKey(s());
    term(s()).send('\x03');
    await settle(500);
  }, needs: ready);

  await step('Keys row', 'Typing through the keyboard (as Gboard sends it)', () async {
    await freshPrompt(s());
    await T.tap(find.byType(TerminalView).first);
    await settle(500);
    check(T.testTextInput.hasAnyClients, 'tapping the terminal did not open the keyboard');
    final base = '${T.testTextInput.editingState?['text'] ?? ''}';
    TextEditingValue v(String text, {bool composing = false}) => TextEditingValue(
          text: base + text,
          selection: TextSelection.collapsed(offset: base.length + text.length),
          composing: composing ? TextRange(start: base.length, end: base.length + text.length) : TextRange.empty,
        );
    // Word by word, with suggestions underlined (composing) until committed.
    T.testTextInput.updateEditingValue(v('ec', composing: true));
    await settle(150);
    T.testTextInput.updateEditingValue(v('echo', composing: true));
    await settle(150);
    T.testTextInput.updateEditingValue(v('echo '));
    await settle(150);
    T.testTextInput.updateEditingValue(v('KBD-OKX'));
    await settle(150);
    // Backspace: the keyboard deletes one character.
    if (base.isNotEmpty) {
      T.testTextInput.updateEditingValue(TextEditingValue(
          text: base.substring(0, base.length - 1), selection: TextSelection.collapsed(offset: base.length - 1)));
    } else {
      note('the terminal gives the keyboard no text to delete, so backspace on a soft keyboard may do nothing');
    }
    await settle(300);
    await enterKey(s());
    await waitUntil(() => RegExp(r'^KBD-OK\s*$', multiLine: true).hasMatch(screen(s())),
        'typed "echo KBD-OKX" + backspace to print KBD-OK. Screen ends with:\n${tail(s())}');
    T.binding.focusManager.primaryFocus?.unfocus();
    await settle(300);
  }, needs: ready);

  await step('Keys row', 'A hardware keyboard works (adb key events)', () async {
    await freshPrompt(s());
    // The step before typed through the test's stand-in keyboard, which
    // holds the app's keyboard channel. Give it back, as on a real phone.
    if (T.testTextInput.isRegistered) T.testTextInput.unregister();
    T.binding.focusManager.primaryFocus?.unfocus();
    await settle(300);
    try {
      term(s()).focus.requestFocus();
      await settle(300);
      await adbShell('input text "echo%sHW-KEYS-OK"');
      await settle(500);
      await adbShell('input keyevent KEYCODE_ENTER');
      await waitUntil(() => RegExp(r'^HW-KEYS-OK\s*$', multiLine: true).hasMatch(screen(s())),
          'keys from a hardware keyboard to reach the shell. Screen ends with:\n${tail(s())}');
      await adbShell('input keyevent KEYCODE_DPAD_UP');
      await settle(500);
      await adbShell('input keyevent KEYCODE_ENTER');
      await waitUntil(() => count(screen(s()), 'HW-KEYS-OK') >= 3, 'Up on the hardware keyboard to recall the command');
      await shot('hardware keyboard');
    } finally {
      // The rest of the test types through the stand-in again.
      T.binding.focusManager.primaryFocus?.unfocus();
      await settle(200);
      if (!T.testTextInput.isRegistered) T.testTextInput.register();
    }
  }, needs: ready);
}

// ---------------------------------------------------------------- 5. paste

Future<void> paste() async {
  const ready = ['Connect the saved host (password from the vault)'];
  TerminalSession s() => current!;

  await step('Paste', 'One line pastes from the keys row', () async {
    await freshPrompt(s());
    await Clipboard.setData(const ClipboardData(text: 'echo PASTE-SINGLE-\$((3*3))'));
    await pressKey('Paste', settleMs: 600);
    check(find.byType(Dialog).evaluate().isEmpty, 'a single line asked before pasting');
    await enterKey(s());
    await waitScreen(s(), RegExp(r'^PASTE-SINGLE-9\s*$', multiLine: true));
  }, needs: ready);

  await step('Paste', 'Several lines ask first, and say what will happen', () async {
    await freshPrompt(s());
    await Clipboard.setData(const ClipboardData(text: 'echo PASTE-ONE\necho PASTE-TWO\n'));
    await pressKey('Paste', settleMs: 800);
    await waitFor(find.textContaining('Paste 2 lines'));
    await shot('multi-line paste question');
    await tapDialog('Paste', settleMs: 1500);
    final ran = RegExp(r'^PASTE-ONE\s*$', multiLine: true).hasMatch(screen(s()));
    await shot('after multi-line paste');
    final dialogSays = find.textContaining('runs as a command').evaluate().isNotEmpty;
    if (!ran) {
      note('After "Paste", the lines sat on the command line until Enter (the shell uses bracketed paste).');
      await enterKey(s());
      await settle(800);
    } else {
      note('Each pasted line ran straight away.');
    }
    final both = RegExp(r'^PASTE-ONE\s*$', multiLine: true).hasMatch(screen(s())) &&
        RegExp(r'^PASTE-TWO\s*$', multiLine: true).hasMatch(screen(s()));
    check(both, 'both pasted lines should have run. Screen ends with:\n${tail(s())}');
    if (!ran && dialogSays) {
      throw Check('The paste question says each line runs when pasted, but with bash (bracketed paste) nothing ran until Enter.');
    }
  }, needs: ready);

  await step('Paste', '"As one line" joins a wrapped command', () async {
    await freshPrompt(s());
    await Clipboard.setData(const ClipboardData(text: 'echo JOINED \\\n  ONE \\\n  LINE'));
    await pressKey('Paste', settleMs: 800);
    await waitFor(inDialog('As one line'));
    await tapDialog('As one line');
    await enterKey(s());
    await waitScreen(s(), RegExp(r'^JOINED ONE LINE\s*$', multiLine: true));
  }, needs: ready);

  await step('Paste', 'Cancel pastes nothing', () async {
    await freshPrompt(s());
    await Clipboard.setData(const ClipboardData(text: 'echo SHOULD-NOT\necho APPEAR'));
    await pressKey('Paste', settleMs: 800);
    await tapDialog('Cancel');
    await settle(800);
    check(!screen(s()).contains('SHOULD-NOT'), 'Cancel still pasted');
  }, needs: ready);

  await step('Paste', 'Hidden characters are removed and reported', () async {
    await freshPrompt(s());
    await Clipboard.setData(const ClipboardData(text: 'echo HID\x1b[31mDEN\x07'));
    await pressKey('Paste', settleMs: 300);
    final msg = await waitSnack('hidden character');
    note('message: $msg');
    await shot('hidden characters message');
    await enterKey(s());
    await waitScreen(s(), 'HID[31mDEN');
    await clearSnacks();
    // A zero-width space is invisible too, and breaks a command silently.
    await Clipboard.setData(const ClipboardData(text: 'echo ZW​CHECK'));
    await pressKey('Paste', settleMs: 600);
    await enterKey(s());
    await settle(600);
    final out = await run(s(), 'history 2 | head -1 | od -c | grep -c 342 || true');
    if (out.trim() != '0' && out.trim().isNotEmpty) {
      note('A zero-width space in pasted text reaches the server unchanged (no warning).');
    }
    await clearSnacks();
  }, needs: ready);

  await step('Paste', 'A long paste arrives whole', () async {
    await freshPrompt(s());
    final long = List.generate(4000, (i) => String.fromCharCode(97 + i % 26)).join();
    await Clipboard.setData(ClipboardData(text: 'echo $long | wc -c'));
    await pressKey('Paste', settleMs: 800);
    await enterKey(s());
    await waitScreen(s(), RegExp(r'^4001\s*$', multiLine: true), timeout: const Duration(seconds: 30));
  }, needs: ready);

  await step('Paste', '"Don\'t ask" is remembered for this host', () async {
    await freshPrompt(s());
    await Clipboard.setData(const ClipboardData(text: 'echo DONTASK-A\necho DONTASK-B'));
    await pressKey('Paste', settleMs: 800);
    await tap(find.textContaining("Don't ask"));
    await tapDialog('Paste', settleMs: 800);
    await enterKey(s());
    await settle(500);
    await Clipboard.setData(const ClipboardData(text: 'echo DONTASK-C\necho DONTASK-D'));
    await tap(tip('Paste'), settleMs: 800);
    check(find.byType(Dialog).evaluate().isEmpty, 'asked again after "Don\'t ask"');
    await enterKey(s());
    await waitScreen(s(), RegExp(r'^DONTASK-D\s*$', multiLine: true));
    // Back to asking, for the rest of the run.
    app.store.kvSet('paste_no_check:${s().hostId}', null);
  }, needs: ready);

  await step('Terminal', 'Copy a selection from the toolbar', () async {
    await run(s(), 'echo COPY-ME-123');
    term(s()).selectAll();
    await settle(300);
    await tap(tip('Copy selection'));
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    check((data?.text ?? '').contains('COPY-ME-123'), 'the clipboard does not hold the selection');
  }, needs: ready);
}

// ---------------------------------------------------------------- 6. tabs and lock

Future<void> tabsAndLock() async {
  const ready = ['Connect the saved host (password from the vault)'];
  await step('Sessions', 'Two tabs on one host, switch between them', () async {
    final first = current!;
    final second = await connectHost('Test box', newTab: true);
    check(second.id != first.id, '"Connect in new tab" reused the open tab');
    await waitConnected(second);
    await nav('Sessions');
    await run(second, 'echo IN-SECOND-TAB');
    await tap(find.descendant(of: find.byType(ListView), matching: find.text(first.title)).first);
    check(currentSession.value == first.id, 'tapping the first tab did not switch to it');
    await shot('two tabs');
    if (first.title == second.title) {
      note('both tabs on one host carry the same name ("${first.title}"), so they look alike in the tab strip');
    }
    // The close buttons come in tab order; close the second tab's own.
    final closes = find.byTooltip('Close ${second.title}');
    final i = app.sessions.sessions.indexOf(second);
    await waitFor(closes);
    final which = closes.evaluate().length > i && i >= 0 ? closes.at(i) : closes.last;
    await tap(which);
    await tapDialog('Disconnect');
    await waitUntil(() => !app.sessions.sessions.contains(second), 'the second tab to close');
    check(app.sessions.sessions.contains(first), 'closing the second tab closed the first one too');
  }, needs: ready);

  await step('Lock', 'Lock with a session open, then unlock', () async {
    final s = current!;
    await nav('Hosts');
    await tap(tip('Lock now'));
    await waitFor(find.text('Vault locked'));
    await waitFor(find.textContaining('still running'));
    await shot('locked with session running');
    await enterField('Master passphrase', 'wrong-passphrase-1');
    await tap(find.widgetWithText(FilledButton, 'Unlock'), settleMs: 1500);
    await waitFor(find.text('Wrong passphrase.'), timeout: const Duration(seconds: 30));
    await unlock(master);
    await waitUnlocked();
    check(s.state == SessionState.connected, 'the session dropped while locked');
    await nav('Sessions');
    final out = await run(s, 'echo STILL-HERE');
    check(out.contains('STILL-HERE'), 'session does not work after unlock');
  }, needs: ready);

  await step('Lock', 'Biometric unlock without a fingerprint set up', () async {
    await openSettings();
    final tile = find.text('Unlock with fingerprint or face');
    await tap(tile, settleMs: 1500);
    final msg = snack();
    note('turning on biometric unlock with none set up: ${msg ?? 'no message'}');
    await shot('biometric setting');
    check(msg != null && msg.contains('No biometrics'), 'no clear message when no fingerprint is set up (got: $msg)');
    await back();
  }, needs: ['Create the vault']);
}

// ---------------------------------------------------------------- 7. connect errors

Future<void> connectErrors() async {
  const ready = ['Create the vault'];
  Future<TerminalSession> quick(String target) async {
    await nav('Hosts');
    await clearSnacks();
    await enterField('Quick connect', target);
    await tap(tip('Connect'), settleMs: 300);
    return current!;
  }

  await step('Connect errors', 'Nothing listening on the port', () async {
    final s = await quick('$sshUser@$runner:2299');
    await waitUntil(() => s.state == SessionState.disconnected, 'the connection to fail');
    await settle(600);
    note('closed port: ${s.error}');
    await shot('closed port');
    check(s.error != null && s.error!.isNotEmpty, 'no error shown for a closed port');
    check(find.text('Reconnect').evaluate().isNotEmpty, 'no Reconnect button');
    app.sessions.close(s);
  }, needs: ready);

  await step('Connect errors', 'Unknown host name', () async {
    final s = await quick('$sshUser@no-such-host.invalid');
    await waitUntil(() => s.state == SessionState.disconnected, 'the connection to fail', timeout: const Duration(seconds: 45));
    await settle(600);
    note('unknown host: ${s.error}');
    await shot('unknown host');
    check(s.error != null && s.error!.isNotEmpty, 'no error shown for an unknown host');
    app.sessions.close(s);
  }, needs: ready);

  await step('Connect errors', 'Cancelling the password prompt', () async {
    final s = await quick('$sshUser@$runner:$sshPort');
    await trustIfAsked(timeout: const Duration(seconds: 5));
    await waitFor(find.textContaining('Password for'), timeout: const Duration(seconds: 25));
    await tapDialog('Cancel');
    await waitUntil(() => s.state == SessionState.disconnected, 'the session to stop');
    await settle(500);
    note('after cancelling the password: ${s.error}');
    await shot('password cancelled');
    app.sessions.close(s);
    await clearSnacks();
  }, needs: ready);
}

// ---------------------------------------------------------------- 8. tmux and reconnect

Future<void> tmuxAndReconnect() async {
  const ready = ['Add a host with the editor'];
  await step('tmux', 'Startup command opens tmux; a dropped link reconnects into it', () async {
    await closeAllSessions();
    final h = hostNamed('Test box')!;
    app.store.update(h.id, {'startup_command': 'tmux new -A -s deep', 'auto_reconnect': true});
    final s = await connectHost('Test box');
    await waitConnected(s);
    await settle(2500);
    final ls = await onServer('tmux ls 2>&1', user: sshUser);
    check(ls.contains('deep'), 'no tmux session "deep" on the server: $ls');
    await typeLine(s, 'echo TMUX-KEEP-\$((7*6))');
    await waitScreen(s, 'TMUX-KEEP-42');
    await shot('inside tmux');
    // The network drops: the server ends the SSH connection.
    await onServer("pkill -f 'sshd: $sshUser' || true");
    await waitUntil(() => s.state == SessionState.disconnected || s.reconnectIn != null, 'the app to notice the drop');
    await settle(500);
    await shot('connection dropped');
    note('after the drop the banner says: ${s.error} (retry in ${s.reconnectIn}s)');
    await waitConnected(s, timeout: const Duration(seconds: 60));
    await settle(3000);
    check(screen(s).contains('TMUX-KEEP-42'), 'after reconnecting, the tmux window with the earlier output is not shown');
    await shot('back in tmux after reconnect');
  }, needs: ready);

  await step('tmux', 'Stop cancels automatic reconnect', () async {
    final s = current!;
    await onServer("pkill -f 'sshd: $sshUser' || true");
    await waitUntil(() => s.reconnectIn != null, 'a reconnect to be scheduled');
    await nav('Sessions');
    await tap(find.widgetWithText(TextButton, 'Stop'));
    await settle(500);
    check(s.reconnectIn == null, 'Stop did not cancel the retry');
    await tap(find.widgetWithText(FilledButton, 'Reconnect'));
    await waitConnected(s);
  }, needs: ['Startup command opens tmux; a dropped link reconnects into it']);

  await step('tmux', 'Clean up tmux', () async {
    await onServer('tmux kill-server || true', user: sshUser);
    final h = hostNamed('Test box')!;
    app.store.update(h.id, {'startup_command': null, 'auto_reconnect': false});
    await closeAllSessions();
  }, needs: ready);
}

// ---------------------------------------------------------------- 9. keys

Future<void> keys() async {
  const ready = ['Add a host with the editor'];
  await step('Keys', 'Generate an Ed25519 key, install it, switch to key only', () async {
    await nav('Vault');
    await tap(find.text('CI password'));
    await waitFor(find.text('Edit credential'));
    await tap(find.text('Generate Ed25519'), settleMs: 1500);
    await waitFor(find.text('Copy public key'));
    await shot('ed25519 key');
    await tap(find.text('Install on server'), settleMs: 500);
    await trustIfAsked(timeout: const Duration(seconds: 8));
    await answerPassword(sshPassword, timeout: const Duration(seconds: 6));
    await waitFor(find.text('Key installed'), timeout: const Duration(seconds: 40));
    await shot('key installed');
    await tapDialog('Switch to key only');
    check(hostNamed('Test box')!.str('auth_order') == AuthOrder.keyOnly, 'host did not switch to key only');
    final keys = await onServer('cat /home/$sshUser/.ssh/authorized_keys');
    check(keys.contains('ssh-ed25519') && keys.contains('@sshsync'), 'key not in authorized_keys');
    await tap(find.widgetWithText(FilledButton, 'Save'));
    final s = await connectHost('Test box');
    await waitConnected(s);
    final log = await onServer("grep -h 'Accepted publickey' /var/log/auth.log 2>/dev/null | tail -1; true");
    note('server log: ${log.trim().isEmpty ? '(sshd logs to stderr)' : log.trim()}');
    check((await run(s, 'echo KEY-LOGIN')).contains('KEY-LOGIN'), 'key login did not give a shell');
    await closeAllSessions();
  }, needs: ready);

  await step('Keys', 'Export the private key: asks for the passphrase again, and the file logs in', () async {
    // Android's own save screen is left out: the file comes here instead.
    String? pem;
    saveFileForTests = (name, bytes) async {
      note('saved as $name');
      pem = utf8.decode(List.of(bytes));
      return true;
    };
    try {
      await nav('Vault');
      await tap(find.text('CI password'));
      await tap(find.text('Export private key'));
      await shot('export key warning');
      await tapDialog('Continue');
      await enterField('Master passphrase', 'not-my-passphrase');
      await tapDialog('Export', settleMs: 1500);
      await waitFor(find.text('That passphrase is wrong.'), timeout: const Duration(seconds: 30));
      await shot('export key wrong passphrase');
      check(pem == null, 'exported with a wrong passphrase');
      await enterField('Master passphrase', master);
      await tapDialog('Export', settleMs: 1500);
      await waitUntil(() => pem != null, 'the exported key', timeout: const Duration(seconds: 30));
    } finally {
      saveFileForTests = null;
    }
    await back();
    final s = app.sessions.open(ConnectSpec(
        label: 'exported', host: runner, port: sshPort, username: sshUser, authOrder: AuthOrder.keyOnly, privateKeyPem: pem));
    currentSession.value = s.id;
    await nav('Sessions');
    await waitConnected(s);
    check((await run(s, 'echo EXPORTED-KEY')).contains('EXPORTED-KEY'), 'the exported key gave no shell');
    await closeAllSessions();
  }, needs: ['Generate an Ed25519 key, install it, switch to key only']);

  await step('Keys', 'Generate an RSA 4096 key', () async {
    await nav('Vault');
    await tap(find.widgetWithText(FloatingActionButton, 'Credential'));
    await enterField('Label', 'RSA test');
    await enterField('Username', sshUser);
    final sw = Stopwatch()..start();
    await tap(find.text('RSA 4096 (older servers)'), settleMs: 200);
    await waitFor(find.text('Copy public key'), timeout: const Duration(seconds: 90));
    note('RSA 4096 took ${sw.elapsedMilliseconds} ms');
    check(sw.elapsedMilliseconds < 20000, 'RSA 4096 took ${sw.elapsedMilliseconds} ms');
    await shot('rsa key');
    await tap(find.widgetWithText(FilledButton, 'Save'));
    await waitFor(find.text('RSA test'));
  }, needs: ['Create the vault']);

  await step('Keys', 'Paste a key without a passphrase', () async {
    final pem = await controlText('/file/id_plain');
    check(pem.contains('PRIVATE KEY'), 'test key not available');
    await nav('Vault');
    await tap(find.widgetWithText(FloatingActionButton, 'Credential'));
    await enterField('Label', 'Plain key');
    await enterField('Username', sshUser);
    await clearSnacks();
    await Clipboard.setData(ClipboardData(text: pem));
    await tap(find.text('Paste key'), settleMs: 600);
    await waitUntil(() => find.text('Copy public key').evaluate().isNotEmpty || snack() != null,
        'the pasted key to load', timeout: const Duration(seconds: 30));
    check(find.text('Copy public key').evaluate().isNotEmpty, 'a key without a passphrase did not load: the app said "${snack()}"');
    await shot('plain pasted key');
    await tap(find.widgetWithText(FilledButton, 'Save'));
    await waitFor(find.text('Plain key'));
  }, needs: ['Create the vault']);

  await step('Keys', 'Paste a key with a passphrase (wrong, then right)', () async {
    final pem = await controlText('/file/id_test');
    check(pem.contains('PRIVATE KEY'), 'test key not available');
    await nav('Vault');
    await tap(find.widgetWithText(FloatingActionButton, 'Credential'));
    await enterField('Label', 'Pasted key');
    await enterField('Username', sshUser);
    await Clipboard.setData(const ClipboardData(text: 'not a key'));
    await tap(find.text('Paste key'), settleMs: 600);
    await waitSnack('does not contain a private key');
    await clearSnacks();
    await Clipboard.setData(ClipboardData(text: pem));
    await tap(find.text('Paste key'), settleMs: 600);
    await waitFor(find.text('Key passphrase'));
    await enter(find.descendant(of: find.byType(Dialog), matching: find.byType(TextField)), 'wrong-pass');
    await tapDialog('OK', settleMs: 2500);
    await waitUntil(() => snack() != null, 'a message after the wrong passphrase', timeout: const Duration(seconds: 30));
    final wrongMsg = snack();
    if (wrongMsg != 'Wrong passphrase for that key.') {
      // What the app's own key code says, with and without a worker isolate.
      String how(Object e) => e is KeyImportException ? 'KeyImportException("${e.message}", wrongPassphrase: ${e.wrongPassphrase})' : '${e.runtimeType}';
      var direct = 'imported', viaIsolate = 'imported';
      try { Keys.import(pem, passphrase: 'wrong-pass'); } catch (e) { direct = how(e); }
      try { await importInIsolate(pem, 'wrong-pass'); } catch (e) { viaIsolate = how(e); }
      note('a wrong key passphrase showed "$wrongMsg" instead of "Wrong passphrase for that key." '
          '(the key code alone says $direct; run in a worker isolate it says $viaIsolate)');
    }
    await clearSnacks();
    await tap(find.text('Paste key'), settleMs: 600);
    await waitFor(find.text('Key passphrase'));
    await enter(find.descendant(of: find.byType(Dialog), matching: find.byType(TextField)), 'Key-Pass-456');
    await tapDialog('OK', settleMs: 2500);
    await waitUntil(() => find.text('Copy public key').evaluate().isNotEmpty || snack() != null,
        'the key to load with the right passphrase', timeout: const Duration(seconds: 30));
    check(find.text('Copy public key').evaluate().isNotEmpty, 'the right passphrase did not load the key: the app said "${snack()}"');
    check(wrongMsg == 'Wrong passphrase for that key.', 'a wrong key passphrase showed "$wrongMsg" instead of saying the passphrase is wrong');
    await shot('pasted key');
    await tap(find.widgetWithText(FilledButton, 'Save'));
    await waitFor(find.text('Pasted key'));
    // Log in with it, on a host of its own.
    final cred = app.credentials.firstWhere((c) => c.str('label') == 'Pasted key');
    app.store.put(RecordType.host, {
      'nickname': 'Pasted key box',
      'hostname': runner,
      'port': sshPort,
      'credential_id': cred.id,
      'auth_order': AuthOrder.keyOnly,
      'tags': <String>[],
    });
    final s = await connectHost('Pasted key box');
    await waitConnected(s);
    check((await run(s, 'echo PASTED-KEY-LOGIN')).contains('PASTED-KEY-LOGIN'), 'no shell with the pasted key');
    await closeAllSessions();
  }, needs: ['Create the vault']);
}

// ---------------------------------------------------------------- 10. jump host and forwards

Future<void> jumpAndForward() async {
  const ready = ['Add a host with the editor'];
  await step('Jump host', 'Reach a host only visible from the first one', () async {
    if (!app.credentials.any((c) => c.str('label') == 'Pasted key')) {
      // The paste step failed; this step is about the jump, so store the
      // same key directly.
      final k = Keys.import(await controlText('/file/id_test'), passphrase: 'Key-Pass-456');
      app.store.put(RecordType.credential, {
        'label': 'Pasted key', 'username': sshUser, 'private_key': k.privatePem,
        'public_key': k.publicLine, 'key_type': k.type, 'key_fingerprint': k.fingerprint,
      });
      await settle(500);
    }
    await nav('Hosts');
    await tap(tip('New host'));
    await enterField('Nickname', 'Inner box');
    await enterField('Hostname or IP', 'inner');
    await enterField('Port', '22');
    await pickDropdown('Credential', 'Pasted key  ·  $sshUser');
    await pickDropdown('Connect via (jump host)', 'Test box');
    await shot('jump host editor');
    await tap(find.widgetWithText(FilledButton, 'Save'));
    await waitFor(find.text('Inner box'));
    final s = await connectHost('Inner box');
    await trustIfAsked(timeout: const Duration(seconds: 15));
    await waitConnected(s);
    final out = await run(s, 'cat /etc/marker; hostname');
    check(out.contains('INNER'), 'did not land on the inner host: $out');
    await shot('inner host terminal');
    await closeAllSessions();
  }, needs: ready);

  await step('Port forward', 'A local forward reaches a web server on the host', () async {
    final h = hostNamed('Test box')!;
    final tile = find.ancestor(of: find.text('Test box'), matching: find.byType(InkWell)).first;
    await nav('Hosts');
    await tap(find.descendant(of: tile, matching: tip('More')));
    await tapText('Edit');
    await waitFor(find.text('Edit host'));
    await tap(find.text('Add forward'));
    await waitFor(find.text('Port forward'));
    final ports = find.descendant(of: find.byType(Dialog), matching: find.widgetWithText(TextField, 'Port'));
    await enter(find.descendant(of: find.byType(Dialog), matching: find.widgetWithText(TextField, 'Listen address')), '127.0.0.1');
    await enter(ports.at(0), '18080');
    await enter(find.descendant(of: find.byType(Dialog), matching: find.widgetWithText(TextField, 'Destination host')), '127.0.0.1');
    await enter(ports.at(1), '8000');
    await shot('forward dialog');
    await tapDialog('Save');
    await tap(find.widgetWithText(FilledButton, 'Save'));
    check(app.store.get(h.id)!.list<Map>('forwards').length == 1, 'forward not saved');
    final s = await connectHost('Test box');
    await waitConnected(s);
    await waitUntil(() => s.forwards.isNotEmpty && s.forwards.first.active, 'the forward to start (${s.forwards.map((f) => f.error)})');
    await shot('forward running');
    final c = HttpClient();
    try {
      final rq = await c.getUrl(Uri.parse('http://127.0.0.1:18080/'));
      final body = await (await rq.close()).transform(utf8.decoder).join();
      check(body.contains('FORWARD-OK-7731'), 'forward answered: $body');
    } finally {
      c.close(force: true);
    }
    await closeAllSessions();
    app.store.update(h.id, {'forwards': <Map>[]});
  }, needs: ready);
}

// ---------------------------------------------------------------- 11. screen, font, settings

Future<void> screenAndSettings() async {
  const ready = ['Connect the saved host (password from the vault)'];
  await step('Screen', 'Rotate to landscape and back', () async {
    final s = await connectHost('Test box');
    await waitConnected(s);
    await nav('Sessions');
    final colsPortrait = int.tryParse((await run(s, 'tput cols')).trim()) ?? 0;
    await adbShell('settings put system accelerometer_rotation 0');
    await adbShell('settings put system user_rotation 1');
    await settle(3000);
    await shot('landscape');
    final wide = find.byType(NavigationRail).evaluate().isNotEmpty;
    note('landscape uses the ${wide ? 'wide (side rail)' : 'phone'} layout');
    final colsLandscape = int.tryParse((await run(s, 'tput cols')).trim()) ?? 0;
    note('terminal columns: portrait $colsPortrait, landscape $colsLandscape');
    check(colsLandscape > colsPortrait, 'the terminal did not get wider in landscape ($colsPortrait → $colsLandscape)');
    check(s.state == SessionState.connected, 'rotation dropped the session');
    await adbShell('settings put system user_rotation 0');
    await settle(3000);
    await shot('portrait again');
  }, needs: ready);

  await step('Screen', 'Font size from Settings and the volume keys', () async {
    final s = current!;
    final before = int.tryParse((await run(s, 'tput cols')).trim()) ?? 0;
    await openSettings();
    final slider = find.byType(Slider).first;
    final box = T.getRect(slider);
    await T.tapAt(Offset(box.left + box.width * 0.75, box.center.dy));
    await settle(600);
    final size = app.setting<double>('font_size');
    note('font size after tapping the slider: $size');
    check(size > 14, 'font size did not change (${size}pt)');
    await shot('font size setting');
    await tap(find.text('Volume keys change font size'));
    await back();
    await nav('Sessions');
    await settle(800);
    final after = int.tryParse((await run(s, 'tput cols')).trim()) ?? 0;
    note('columns at 14 pt: $before, at ${size.round()} pt: $after');
    check(after < before, 'a bigger font did not reduce the columns');
    await shot('bigger font');
    term(s).focus.requestFocus();
    await settle(300);
    await adbShell('input keyevent KEYCODE_VOLUME_DOWN');
    await adbShell('input keyevent KEYCODE_VOLUME_DOWN');
    await settle(800);
    final vol = app.setting<double>('font_size');
    note('font size after two volume-down presses: $vol');
    check(vol < size, 'the volume keys did not change the font size');
    app.setSetting('font_size', 14.0);
    app.setSetting('volume_zoom', false);
    await closeAllSessions();
  }, needs: ready);

  await step('Settings', 'Change the master passphrase', () async {
    await openSettings();
    await tap(find.text('Change master passphrase'));
    await enterField('Current passphrase', 'not-my-passphrase');
    await enterField('New passphrase', secondPass);
    await enterField('Repeat new passphrase', secondPass);
    await tapDialog('Change', settleMs: 2500);
    await waitFor(find.text('The current passphrase is wrong.'), timeout: const Duration(seconds: 30));
    await enterField('Current passphrase', master);
    await tapDialog('Change', settleMs: 2500);
    await waitSnack('Passphrase changed.', timeout: const Duration(seconds: 30));
    master = secondPass;
    await back();
    await tap(tip('Lock now'));
    await unlock(secondPass);
    await waitUnlocked();
  }, needs: ['Create the vault']);

  await step('Settings', 'Encrypted backup round trip', () async {
    // The file picker is Android's own screen, so the backup format is
    // checked here and the screens only as far as the picker.
    final file = await Backup.export(app.store, 'Backup-Pass-1234');
    final other = Vault(app.crypto);
    final slot = await other.create('Other-Device-Pass-1');
    final store = Store.memory(other)..kvSet('keyslot', slot.encode());
    var wrong = false;
    try {
      await Backup.import(store, file, 'wrong-backup-pass');
    } on CryptoException {
      wrong = true;
    }
    check(wrong, 'a wrong backup passphrase was not refused');
    final n = await Backup.import(store, file, 'Backup-Pass-1234');
    final hosts = store.list(RecordType.host).map((h) => h.str('nickname')).toList();
    note('backup restored $n records; hosts: ${hosts.join(', ')}');
    // Everything in the vault comes back, whatever earlier steps added.
    final mine = app.hosts.map((h) => h.str('nickname')).toSet();
    check(hosts.toSet().containsAll(mine) && mine.isNotEmpty, 'the restored backup has hosts ${hosts.join(', ')}, the vault has ${mine.join(', ')}');
    check(store.list(RecordType.credential).length == app.credentials.length, 'the restored backup has a different number of credentials');
    final ci = store.list(RecordType.credential).where((c) => c.str('label') == 'CI password');
    if (ci.isNotEmpty) check(ci.first.get<String>('password') == sshPassword, 'the restored password is wrong');
    await openSettings();
    await tap(find.text('Export encrypted backup'));
    await enter(find.descendant(of: find.byType(Dialog), matching: find.byType(TextField)), 'short');
    await tapDialog('Export');
    await waitSnack('12 characters');
    await shot('backup passphrase too short');
    await clearSnacks();
    await back();
  }, needs: ['Create the vault']);
}

// ---------------------------------------------------------------- 12. sync

Future<void> syncDeepDive() async {
  const ready = ['Create the vault'];
  String inviteCode = '', syncKey = '';
  Store? bStore;
  SyncEngine? bEngine;
  HttpSyncApi? bApi;
  Vault? bVault;

  Future<void> bSync() async {
    var ok = await bEngine!.syncOnce();
    if (!ok && '${bEngine!.current.error}'.contains('ClientException')) {
      // The server closes idle connections after a few seconds; a reused
      // one fails once. Device B is the test's own client, so try again.
      note('device B: ${bEngine!.current.error}; trying again');
      ok = await bEngine!.syncOnce();
    }
    note('device B sync: ${bEngine!.current.phase.name}${bEngine!.current.error != null ? ' (${bEngine!.current.error})' : ''}');
    check(ok || bEngine!.current.phase == SyncPhase.idle, 'device B could not sync: ${bEngine!.current.error}');
  }

  await step('Sync', 'Sync tab before connecting, with the setup guide link', () async {
    await closeAllSessions();
    await nav('Sync');
    await waitFor(find.text('Sync is off'));
    check(find.text('How to set up a server').evaluate().isNotEmpty, 'no "How to set up a server" link on the Sync tab');
    await shot('sync is off');
  }, needs: ready);

  await step('Sync', 'The server setup guide opens in the browser', () async {
    final c = HttpClient();
    try {
      final rq = await c.getUrl(Uri.parse('https://cstone1983.github.io/synced-ssh-client/server.html'));
      final rs = await rq.close();
      final body = await rs.transform(utf8.decoder).join();
      note('guide page answered ${rs.statusCode} (${body.length} bytes)');
      check(rs.statusCode == 200, 'the guide page answered ${rs.statusCode}');
    } finally {
      c.close(force: true);
    }
    await tap(find.text('How to set up a server'), settleMs: 200);
    // The app is now behind the browser; Flutter draws nothing meanwhile.
    var front = '';
    for (var i = 0; i < 20; i++) {
      await sleep(500);
      front = await focusedWindow();
      if (!front.contains('sshsync')) break;
    }
    note('after tapping the link: $front');
    await sleep(2500);
    await sysShot('setup guide in the browser');
    final opened = !front.contains('sshsync');
    await adbShell('am start -n dev.sshsync.sshsync.dev/dev.sshsync.sshsync.MainActivity');
    for (var i = 0; i < 30 && WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed; i++) {
      await sleep(500);
    }
    await settle(1500);
    if (!opened) {
      final msg = snack();
      check(msg != null && msg.contains('copied'), 'tapping the guide link did nothing (no browser and no message)');
      note('no browser opened; the app said: $msg');
    }
  }, needs: ['Sync tab before connecting, with the setup guide link']);

  await step('Sync', 'Connect screen: no fingerprint, wrong code', () async {
    await nav('Sync');
    await tap(find.text('Connect to server'));
    await waitFor(find.text('Connect to sync server'));
    check(find.text('How to set up a server').evaluate().isNotEmpty, 'no "How to set up a server" link on the Connect screen');
    await enterField('Server address', syncUrl);
    final code = (await control('/bootstrap-code'))['code'] as String;
    await enterField('One-time enrollment code', code);
    await enterField('Name for this device', 'Emulator phone');
    await tap(find.widgetWithText(FilledButton, 'Connect'), settleMs: 300);
    await waitFor(find.textContaining('Could not reach the server'), timeout: const Duration(seconds: 30));
    await shot('self-signed without fingerprint');
    await tap(find.text('Advanced'));
    await enterField('Certificate SHA-256 fingerprint (optional)', syncPin);
    await enterField('One-time enrollment code', 'AAAAA-BBBBB');
    await enrollSlot();
    await tap(find.widgetWithText(FilledButton, 'Connect'), settleMs: 300);
    await waitFor(find.text('That enrollment code is wrong, used or expired.'), timeout: const Duration(seconds: 30));
    await shot('wrong enrollment code');
  }, needs: ready);

  await step('Sync', 'Connect with the server\'s code', () async {
    // The code the server prints at its first start lasts 10 minutes and the
    // test reaches this point later than that, so make a fresh one the way
    // the setup guide says (sshsync enroll-code on the server).
    final code = (await control('/enroll-code'))['code'] as String;
    await enterField('One-time enrollment code', code);
    await enrollSlot();
    await tap(find.widgetWithText(FilledButton, 'Connect'), settleMs: 300);
    await waitGone(find.text('Connect to sync server'), timeout: const Duration(seconds: 45));
    await waitUntil(() => syncTitle() == 'Up to date', 'Sync to say "Up to date" (shows ${syncTitle()})', timeout: const Duration(seconds: 45));
    await waitFor(find.textContaining('(this device)'), timeout: const Duration(seconds: 20));
    await shot('sync up to date');
  }, needs: ['Connect screen: no fingerprint, wrong code']);

  const connected = ['Connect with the server\'s code'];

  await step('Sync', 'Add device shows a code and the sync key', () async {
    await tap(find.text('Add device'));
    await waitFor(find.text('One-time code'), timeout: const Duration(seconds: 20));
    inviteCode = valueUnder('One-time code');
    syncKey = valueUnder('Sync key');
    check(RegExp(r'^[A-Z0-9]{5}-[A-Z0-9]{5}$').hasMatch(inviteCode), 'odd code: $inviteCode');
    check(syncKey.replaceAll(RegExp(r'[\s-]'), '').length >= 40, 'odd sync key length');
    await shot('add device');
    await back();
  }, needs: connected);

  await step('Sync', 'Second device joins and gets everything', () async {
    await enrollSlot();
    final client = HttpSyncApi.pinnedClient(syncPin);
    final e = await HttpSyncApi.enroll(syncUrl, inviteCode, 'CI tablet', 'android', client: client);
    bApi = HttpSyncApi(syncUrl, e.token, client: HttpSyncApi.pinnedClient(syncPin));
    final remote = await bApi!.getKeyslot();
    check(remote != null, 'no keyslot on the server');
    final sk = SyncKey.parse(syncKey);
    final slot = SyncKey.openKeyslot(app.crypto, sk, remote!.blob);
    bVault = Vault(app.crypto);
    await bVault!.unlock(slot, master);
    bStore = Store.memory(bVault!)
      ..kvSet('keyslot', slot.encode())
      ..kvSet('keyslot_version', '${remote.version}');
    bEngine = SyncEngine(bStore!, bApi!, syncKey: sk);
    await bSync();
    final names = bStore!.list(RecordType.host).map((h) => h.str('nickname')).toList();
    note('device B has hosts: ${names.join(', ')}');
    final want = app.hosts.map((h) => h.str('nickname')).toSet();
    final lost = want.difference(names.toSet());
    check(lost.isEmpty, 'device B is missing hosts: ${lost.join(', ')}');
    final cred = bStore!.list(RecordType.credential).firstWhere((c) => c.str('label') == 'CI password');
    check(cred.get<String>('password') == sshPassword && '${cred.get<String>('private_key')}'.contains('PRIVATE KEY'),
        'device B did not get the password and key');
    final raw = await bApi!.pull('0');
    final leak = raw.changes.any((c) => utf8.decode(c.blob, allowMalformed: true).contains('Test box'));
    check(!leak, 'host names are readable on the server');
  }, needs: connected, timeout: const Duration(minutes: 4));

  const both = ['Second device joins and gets everything'];

  await step('Sync', 'A host added on the other device shows up', () async {
    bStore!.put(RecordType.host, {'nickname': 'Tablet host', 'hostname': '192.0.2.10', 'port': 22, 'tags': <String>[]});
    await bSync();
    await nav('Sync');
    await syncNowUi();
    await nav('Hosts');
    await waitFor(find.text('Tablet host'), timeout: const Duration(seconds: 20));
    await shot('host from the other device');
  }, needs: both);

  await step('Sync', 'Hosts suggested on the server wait for Add or Dismiss', () async {
    Future<String> server(String command) async {
      final r = await control('/exec/sshsync-test', method: 'POST', body: 'sshsync $command');
      check(r['code'] == 0, 'sshsync $command: $r');
      return '${r['out']}';
    }

    await server("suggest-host --name 'Suggested NAS' --address 192.0.2.20 --port 2222 --login 'ci password'");
    await server("suggest-host --name 'Not mine' --address other.example");
    await nav('Sync');
    await syncNowUi();
    await nav('Hosts');
    await waitFor(find.text('2 new hosts'), timeout: const Duration(seconds: 20));
    check(find.text('$sshUser@192.0.2.20:2222').evaluate().isNotEmpty, 'the full address is not shown');
    check(!app.hosts.any((h) => h.str('nickname') == 'Suggested NAS'), 'in the vault before a tap');
    await shot('suggested hosts');
    await tap(find.text('Add').first);
    final nas = app.hosts.where((h) => h.str('nickname') == 'Suggested NAS').firstOrNull;
    check(nas != null && nas.integer('port') == 2222, 'Add did not save it');
    check(ConnectSpec.fromHost(app.store, nas!).password == sshPassword, 'it is not linked to the saved login');
    await waitFor(find.text('1 new host'));
    await tap(find.text('Dismiss').first);
    await waitGone(find.text('1 new host'));
    await shot('suggested host added');
    await waitUntil(() => app.store.pendingCount == 0, 'the new host to upload', timeout: const Duration(seconds: 40));
    await sleep(1500);
    final left = await server('suggested-hosts');
    check(left.contains('No hosts are waiting'), 'still on the server: $left');
    await bSync();
    check(bStore!.list(RecordType.host).any((h) => h.str('hostname') == '192.0.2.20'), 'the other device did not get it');
    check(!bStore!.list(RecordType.host).any((h) => h.str('hostname') == 'other.example'), 'the dismissed one was added');
  }, needs: both);

  await step('Sync', 'Same field edited on both: conflict to review', () async {
    final h = hostNamed('Test box')!;
    final bh = bStore!.list(RecordType.host).firstWhere((x) => x.str('nickname') == 'Test box');
    bStore!.update(bh.id, {'notes': 'edited on the tablet'});
    await bSync();
    final tile = find.ancestor(of: find.text('Test box'), matching: find.byType(InkWell)).first;
    await nav('Hosts');
    await tap(find.descendant(of: tile, matching: tip('More')));
    await tapText('Edit');
    await enterField('Notes', 'edited on the phone');
    await tap(find.widgetWithText(FilledButton, 'Save'));
    await nav('Sync');
    await syncNowUi();
    await waitFor(find.textContaining(RegExp('conflicts to review', caseSensitive: false)), timeout: const Duration(seconds: 20));
    await shot('conflict to review');
    final kept = app.store.get(h.id)!.str('notes');
    note('after the conflict the phone shows notes "$kept"');
    await tap(find.text('Use the other value').first);
    await settle(600);
    await syncNowUi();
    await bSync();
    final a = app.store.get(h.id)!.str('notes');
    final b = bStore!.get(bh.id)!.str('notes');
    check(a == b, 'devices disagree after resolving: phone "$a", tablet "$b"');
  }, needs: both);

  await step('Sync', 'Deleted on one, edited on the other', () async {
    final bh = bStore!.list(RecordType.host).firstWhere((x) => x.str('nickname') == 'Tablet host');
    bStore!.delete(bh.id);
    await bSync();
    app.store.update(bh.id, {'hostname': '192.0.2.11'});
    await nav('Sync');
    await syncNowUi();
    await waitFor(find.textContaining('was deleted on one device'), timeout: const Duration(seconds: 20));
    await shot('delete versus edit');
    await tap(find.text('Restore edited version'));
    await settle(600);
    await syncNowUi();
    await bSync();
    check(bStore!.list(RecordType.host).any((x) => x.str('nickname') == 'Tablet host'), 'the restored host did not reach the tablet');
  }, needs: both);

  await step('Sync', 'Server down: work offline, catch up later', () async {
    await control('/docker/stop/sshsync-test', method: 'POST');
    final h = hostNamed('Test box')!;
    app.store.update(h.id, {'tags': ['ci', 'emulator', 'offline-edit']});
    await nav('Sync');
    await tap(find.widgetWithText(FilledButton, 'Sync now'), settleMs: 300);
    await waitUntil(() => syncTitle() == 'Offline' || syncTitle() == 'Sync problem', 'Sync to show the server is gone (${syncTitle()})',
        timeout: const Duration(seconds: 45));
    note('with the server down the Sync tab says: ${syncTitle()}');
    await waitFor(find.textContaining('Host: Test box'));
    await shot('offline with pending change');
    check(syncTitle() == 'Offline', 'server down shows "${syncTitle()}" rather than Offline');
    await control('/docker/start/sshsync-test', method: 'POST');
    await settle(2000);
    await syncNowUi();
    await waitUntil(() => syncTitle() == 'Up to date', 'Up to date after the server is back (${syncTitle()})', timeout: const Duration(seconds: 45));
    await waitFor(find.text('Nothing pending.'));
    await shot('caught up');
    await bSync();
    final b = bStore!.list(RecordType.host).firstWhere((x) => x.str('nickname') == 'Test box');
    check(b.list<String>('tags').contains('offline-edit'), 'the offline edit did not reach the tablet');
  }, needs: both, timeout: const Duration(minutes: 4));

  await step('Sync', 'The passphrase change reached the other device', () async {
    final remote = await bApi!.getKeyslot();
    final slot = SyncKey.openKeyslot(app.crypto, SyncKey.parse(syncKey), remote!.blob);
    final v = Vault(app.crypto);
    await v.unlock(slot, secondPass);
    note('the server keyslot opens with the new passphrase (version ${remote.version})');
  }, needs: [...both, 'Change the master passphrase']);

  await step('Sync', 'Revoke the other device', () async {
    await nav('Sync');
    await syncNowUi();
    final row = find.ancestor(of: find.textContaining('CI tablet'), matching: find.byType(ListTile)).first;
    await tap(find.descendant(of: row, matching: find.text('Revoke')));
    await tapDialog('Revoke', settleMs: 1500);
    final end = DateTime.now().add(const Duration(seconds: 15));
    while (find.text('Revoked').evaluate().isEmpty && DateTime.now().isBefore(end)) {
      await pump(const Duration(milliseconds: 200));
    }
    await shot('device revoked');
    if (find.text('Revoked').evaluate().isEmpty) {
      final list = await app.sync.api!.devices();
      final tablet = list.where((d) => d.name == 'CI tablet');
      final onServer = tablet.isNotEmpty && tablet.first.revoked;
      throw Check('the device list did not refresh to show "Revoked"'
          '${onServer ? ' (the server has it revoked)' : ', and the server does not show CI tablet as revoked'}');
    }
    await bEngine!.syncOnce();
    check(bEngine!.current.phase == SyncPhase.revoked, 'the revoked device still syncs (${bEngine!.current.phase.name})');
    bEngine!.dispose();
    bApi!.close();
  }, needs: both);

  await step('Sync', 'Erase this device', () async {
    await openSettings();
    await tap(find.text('Erase this device'));
    await waitFor(find.text('Erase this device?'));
    await shot('erase question');
    await tapDialog('Erase', settleMs: 2000);
    await waitFor(find.text('Create your vault'), timeout: const Duration(seconds: 30));
  }, needs: connected);

  await step('Sync', 'Join again: code by "Telegram", rate limit', () async {
    await tap(find.text('I already have a vault on another device'));
    await waitFor(find.text('Join existing vault'));
    await enterField('Server address', syncUrl);
    await tap(find.text('Advanced'));
    await enterField('Certificate SHA-256 fingerprint (optional)', syncPin);
    await enterField('Name for this device', 'Emulator phone again');
    final before = ((await control('/telegram'))['codes'] as List).length;
    for (var i = 1; i <= 3; i++) {
      await tap(find.text('Send code to Telegram'), settleMs: 300);
      await waitFor(find.text('Code sent. Check Telegram and type it below.'), timeout: const Duration(seconds: 25));
      if (i == 1) await shot('code sent');
      final codes = (await control('/telegram'))['codes'] as List;
      check(codes.length == before + i, 'the server did not send code $i (it sent ${codes.length - before})');
    }
    final msg = ((await control('/telegram'))['messages'] as List).last as Map;
    note('the Telegram message carries: ${msg.keys.join(', ')} (device "${msg['device_name']}", platform ${msg['platform']})');
    await tap(find.text('Send code to Telegram'), settleMs: 300);
    await waitFor(find.text('Too many codes requested. Wait a few minutes and try again.'), timeout: const Duration(seconds: 25));
    await shot('too many codes');
  }, needs: ['Erase this device']);

  // Opens "Join existing vault" from the first screen and fills in the server.
  Future<void> openJoin(String deviceName) async {
    await tap(find.text('I already have a vault on another device'));
    await waitFor(find.text('Join existing vault'));
    await enterField('Server address', syncUrl);
    await tap(find.text('Advanced'));
    await enterField('Certificate SHA-256 fingerprint (optional)', syncPin);
    await enterField('Name for this device', deviceName);
  }

  await step('Sync', 'Leaving after a wrong passphrase removes the half-joined device', () async {
    final codes = ((await control('/telegram'))['codes'] as List).cast<String>();
    check(codes.length >= 3, 'fewer than three codes were sent');
    await enterField('Name for this device', 'Abandoned join');
    await enterField('One-time enrollment code', codes.first);
    await enterField('Sync key', syncKey);
    await enterField('Master passphrase', 'not-the-master-pass');
    await enrollSlot();
    await tap(find.widgetWithText(FilledButton, 'Join'), settleMs: 300);
    await waitFor(find.text('Wrong master passphrase.'), timeout: const Duration(seconds: 45));
    await back();
    await waitFor(find.text('Create your vault'), timeout: const Duration(seconds: 20));
    await settle(1500);
    // Checked on the server once this phone has joined (next step).
    await openJoin('Emulator phone again');
  }, needs: ['Join again: code by "Telegram", rate limit']);

  await step('Sync', 'Wrong passphrase on join, then the same code again', () async {
    if (find.text('Join existing vault').evaluate().isEmpty) {
      note('the join screen was not open; opening it');
      await openJoin('Emulator phone again');
    }
    final codes = ((await control('/telegram'))['codes'] as List).cast<String>();
    final code = codes.last;
    await enterField('One-time enrollment code', code);
    await enterField('Sync key', syncKey);
    await enterField('Master passphrase', 'not-the-master-pass');
    await enrollSlot();
    await tap(find.widgetWithText(FilledButton, 'Join'), settleMs: 300);
    await waitFor(find.text('Wrong master passphrase.'), timeout: const Duration(seconds: 45));
    await shot('wrong passphrase on join');
    await enterField('Master passphrase', master);
    await tap(find.widgetWithText(FilledButton, 'Join'), settleMs: 1500);
    // Finished when the vault opens, the screen closes, or the Join button
    // is back (it shows a spinner while working).
    await waitUntil(
        () => app.unlocked || find.text('Join existing vault').evaluate().isEmpty || find.widgetWithText(FilledButton, 'Join').evaluate().isNotEmpty,
        'the second try to finish', timeout: const Duration(seconds: 60));
    await settle(800);
    await shot('second try with the same code');
    if (!app.unlocked) {
      const used = 'That enrollment code is wrong, used or expired.';
      if (find.text(used).evaluate().isNotEmpty) {
        throw Check('After a wrong master passphrase the code is used up: typing the right passphrase with the same code fails with '
            '"$used" The person has to ask for a new code.');
      }
      throw Check('the second try with the right passphrase did not open the vault. ${onScreen()}');
    }
    await waitUntil(() => app.sync.api != null, 'sync to be connected', timeout: const Duration(seconds: 30));
    final list = await app.sync.api!.devices();
    final mine = list.where((d) => d.name == 'Emulator phone again' && !d.revoked).length;
    final abandoned = list.where((d) => d.name == 'Abandoned join');
    note('server devices: ${list.map((d) => '${d.name}${d.revoked ? ' (revoked)' : ''}').join(', ')}');
    check(mine == 1, 'the server lists $mine active devices for this phone after the retry, not 1');
    check(abandoned.every((d) => d.revoked), 'the device from the try that was left after a wrong passphrase is still active on the server');
  }, needs: ['Join again: code by "Telegram", rate limit']);

  await step('Sync', 'Join with a fresh code restores everything', () async {
    if (!app.unlocked && find.text('Join existing vault').evaluate().isEmpty) {
      note('the join screen had closed; opening it again');
      await tap(find.text('I already have a vault on another device'));
      await waitFor(find.text('Join existing vault'));
      await enterField('Server address', syncUrl);
      await tap(find.text('Advanced'));
      await enterField('Certificate SHA-256 fingerprint (optional)', syncPin);
      await enterField('Name for this device', 'Emulator phone again');
      await enterField('Sync key', syncKey);
      await enterField('Master passphrase', master);
    }
    if (!app.unlocked) {
      final codes = ((await control('/telegram'))['codes'] as List).cast<String>();
      // Codes 1 and 2 of the three were never used.
      await enterField('One-time enrollment code', codes[codes.length - 2]);
      await enrollSlot();
      await tap(find.widgetWithText(FilledButton, 'Join'), settleMs: 300);
      await waitUnlocked();
    }
    await waitFor(find.text('Hosts'), timeout: const Duration(seconds: 30));
    await waitFor(find.text('Test box'), timeout: const Duration(seconds: 30));
    await shot('restored from sync');
    final s = await connectHost('Test box');
    await waitConnected(s);
    check((await run(s, 'echo RESTORED-LOGIN')).contains('RESTORED-LOGIN'), 'no login after restoring');
  }, needs: ['Join again: code by "Telegram", rate limit'], timeout: const Duration(minutes: 4));
}

// ---------------------------------------------------------------- 13. background

Future<void> backgroundAndReturn() async {
  await step('Background', 'The notification shows open sessions', () async {
    if (!app.unlocked && find.text('Create your vault').evaluate().isNotEmpty) {
      note('the sync steps left this phone without a vault, so the background steps start a new one');
      await enterField('Master passphrase', master);
      await enterField('Repeat passphrase', master);
      await tap(find.text('I understand it cannot be recovered'));
      await tap(find.widgetWithText(FilledButton, 'Create vault'), settleMs: 300);
      await waitUnlocked();
      await waitFor(find.text('Hosts'), timeout: const Duration(seconds: 30));
    }
    if (current == null && hostNamed('Test box') == null) {
      final cred = app.store.put(RecordType.credential, {'label': 'Background', 'username': sshUser, 'password': sshPassword});
      app.store.put(RecordType.host, {
        'nickname': 'Test box', 'hostname': runner, 'port': sshPort, 'credential_id': cred,
        'auth_order': AuthOrder.passwordOnly, 'tags': <String>[],
      });
      await settle(500);
    }
    var s = current;
    if (s == null) {
      s = await connectHost('Test box');
      await trustIfAsked(timeout: const Duration(seconds: 10));
    }
    await waitConnected(s);
    await adbShell('cmd statusbar expand-notifications');
    await sleep(2000);
    await sysShot('notification shade');
    final texts = await sysTexts();
    await adbShell('cmd statusbar collapse');
    await sleep(800);
    final line = texts.firstWhere((x) => x.contains('SSH session'), orElse: () => '');
    note('notification: ${line.isEmpty ? '(not found)' : line}');
    check(line.isNotEmpty, 'no "SSH session active" notification. Seen: ${texts.take(20).join(' | ')}');
    check(texts.any((x) => x.toLowerCase().contains('disconnect all')), 'no "Disconnect all" button on the notification');
    await settle(500);
  }, needs: const ['Create the vault']);

  await step('Background', 'Swipe the app away from recents and come back', () async {
    final s = current!;
    await typeLine(s, 'echo BEFORE-SWIPE');
    await settle(500);
    await adbShell('input keyevent KEYCODE_HOME');
    await sleep(1500);
    await adbShell('input keyevent KEYCODE_APP_SWITCH');
    await sleep(2000);
    await sysShot('recents');
    // Swipe the app's card up and away.
    await adbShell('input swipe 540 1300 540 100 250');
    await sleep(4000);
    final alive = (await adbShell('pidof dev.sshsync.sshsync.dev')).trim();
    final onServerNow = await onServer("pgrep -u $sshUser -f 'sshd: $sshUser' | wc -l");
    note('after the swipe: app process ${alive.isEmpty ? 'gone' : 'alive'}, sshd sessions for $sshUser: ${onServerNow.trim()}');
    check(alive.isNotEmpty, 'the app process died when swiped away');
    // While away, the session must still work: have the server prove it.
    await sleep(15000);
    final still = await onServer("pgrep -u $sshUser -f 'sshd: $sshUser' | wc -l");
    check((int.tryParse(still.trim()) ?? 0) > 0, 'the SSH session ended while the app was in the background');
    await adbShell('monkey -p dev.sshsync.sshsync.dev -c android.intent.category.LAUNCHER 1');
    for (var i = 0; i < 30 && WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed; i++) {
      await sleep(500);
    }
    await settle(2500);
    await shot('back after swipe');
    note('back in the app: ${find.text('Vault locked').evaluate().isNotEmpty ? 'locked screen' : 'unlocked'}; session ${s.state.name}');
    check(app.sessions.sessions.contains(s) && s.state == SessionState.connected, 'the session did not survive the swipe (${s.state.name})');
    if (!app.unlocked) await unlock(master);
    await nav('Sessions');
    final out = await run(s, 'echo AFTER-SWIPE');
    check(out.contains('AFTER-SWIPE'), 'the session does not answer after coming back');
    await shot('session after swipe');
  }, needs: ['The notification shows open sessions'], timeout: const Duration(minutes: 3));
}
