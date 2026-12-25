// Drives the real Windows app on a CI runner: its native parts, SSH to
// Windows' own OpenSSH server, port forwards, jump hosts, PuTTY import, and
// Pro reaching this PC from a phone through the real sync server.
//
//   tests/windows/servers.ps1            starts the servers
//   flutter test integration_test/windows_test.dart -d windows
//
// Refuses to run anywhere but CI: it writes to the registry and to the
// app's real data folder.
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sshsync/main.dart' as app_main;
import 'package:sshsync/platform.dart';
import 'package:sshsync/pro.dart';
import 'package:sshsync/services.dart';
import 'package:sshsync/ui/pro.dart';
import 'package:sshsync/ui/terminal.dart';
import 'package:sshsync/ui/vault.dart';
import 'package:sshsync/updater.dart';
import 'package:sshsync_core/sshsync_core.dart';

const master = 'Windows-Test-Pass-2026';
const sshUser = 'tester', sshPassword = 'Harbor-Gull-7!';
const syncUrl = 'http://127.0.0.1:8080';
final outDir = Directory(Platform.environment['WINDOWS_TEST_OUT'] ?? '${Directory.systemTemp.path}\\sshsync-test');

late WidgetTester T;
final results = <String>[];
final failed = <String>[];

Future<void> settle([int ms = 500]) async {
  final end = DateTime.now().add(Duration(milliseconds: ms));
  do {
    await T.pump(const Duration(milliseconds: 50));
  } while (DateTime.now().isBefore(end));
}

Future<void> until(bool Function() ok, String what, {int seconds = 30}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!ok()) {
    if (DateTime.now().isAfter(end)) throw StateError('Timed out waiting for $what. On screen: ${onScreen()}');
    await T.pump(const Duration(milliseconds: 100));
  }
}

String onScreen() => find
    .byType(Text)
    .hitTestable()
    .evaluate()
    .map((e) => (e.widget as Text).data ?? '')
    .where((t) => t.isNotEmpty)
    .toSet()
    .take(40)
    .join(' | ');

Future<void> see(Finder f, {int seconds = 30}) => until(() => f.evaluate().isNotEmpty, '$f', seconds: seconds);

Future<void> tap(Finder f) async {
  await see(f);
  try {
    await T.ensureVisible(f.first);
  } catch (_) {}
  await T.pump();
  await T.tap(f.first);
  await settle();
}

Finder field(String label) => find.ancestor(of: find.text(label), matching: find.byType(TextField));
Finder inDialog(Finder f) => find.descendant(of: find.byType(Dialog), matching: f);

Future<void> enter(String label, String value) async {
  await see(field(label));
  await T.enterText(field(label).first, value);
  await settle(200);
}

var _shot = 0;
Future<void> shot(String name) async {
  await T.pump(const Duration(milliseconds: 50));
  try {
    final rv = T.binding.renderViews.first;
    // ignore: invalid_use_of_protected_member
    final layer = rv.debugLayer! as OffsetLayer;
    final img = await layer.toImage(Offset.zero & rv.flutterView.physicalSize);
    final png = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    final file = '${(++_shot).toString().padLeft(2, '0')}-$name';
    File('${outDir.path}\\$file.png').writeAsBytesSync(png!.buffer.asUint8List());
    if (Platform.environment['TEST_THUMBNAILS'] != null) {
      // Small copies in the log, for where artifacts can't be downloaded.
      final small = await layer.toImage(Offset.zero & rv.flutterView.physicalSize, pixelRatio: 0.6);
      final bytes = await small.toByteData(format: ui.ImageByteFormat.png);
      small.dispose();
      // ignore: avoid_print
      print('THUMB $file ${base64.encode(bytes!.buffer.asUint8List())}');
    }
  } catch (e) {
    note('screenshot $name failed: $e');
  }
}

void note(String s) {
  results.add('  - $s');
  // ignore: avoid_print
  print('NOTE $s');
}

/// One failing step doesn't hide the others.
Future<void> step(String name, Future<void> Function() body) async {
  final sw = Stopwatch()..start();
  // ignore: avoid_print
  print('STEP $name');
  try {
    await body();
    results.add('- pass: $name (${sw.elapsedMilliseconds} ms)');
  } catch (e, st) {
    failed.add(name);
    results.add('- **FAIL: $name**: $e');
    // ignore: avoid_print
    print('FAIL $name: $e\n${st.toString().split('\n').take(12).join('\n')}');
    await shot('fail-${name.replaceAll(RegExp('[^A-Za-z0-9]+'), '-')}');
    app_main.navKey.currentState?.popUntil((r) => r.isFirst);
    await settle();
  }
  File('${outDir.path}\\summary.md').writeAsStringSync('${results.join('\n')}\n');
}

App get app => App.i;
TerminalSession get session => app.sessions.sessions.firstWhere((s) => s.id == currentSession.value);
String screen([TerminalSession? s]) => Terms.of(s ?? session).terminal.buffer.getText();

/// Runs a command in the shell and waits for its output. The marker is
/// split in what is typed, so the echo of the line doesn't count.
Future<void> shell(String command, String expected, {TerminalSession? on}) async {
  final s = on ?? session;
  Terms.of(s).send('$command\r');
  await until(() => screen(s).contains(expected), '"$expected" from "$command". Terminal:\n${screen(s).trimRight()}');
}

Future<TerminalSession> open(String nickname) async {
  final host = app.hosts.firstWhere((h) => h.str('nickname') == nickname);
  final s = app.connect(host);
  currentSession.value = s.id;
  final end = DateTime.now().add(const Duration(seconds: 60));
  while (s.state != SessionState.connected) {
    if (DateTime.now().isAfter(end)) throw StateError('$nickname did not connect: ${s.state.name} ${s.error}');
    if (inDialog(find.text('Trust and connect')).evaluate().isNotEmpty) {
      await shot('trust-host');
      await tap(inDialog(find.text('Trust and connect')));
    }
    await T.pump(const Duration(milliseconds: 100));
  }
  await settle(1500);
  return s;
}

/// The sync server's own command, as `docker exec ... sshsync` would run it.
Future<String> serverCli(List<String> args) async {
  final server = Directory('${Platform.environment['GITHUB_WORKSPACE']}\\server');
  final r = await Process.run('${server.path}\\.venv\\Scripts\\python.exe', ['-m', 'app.cli', ...args],
      workingDirectory: server.path);
  if (r.exitCode != 0) throw StateError('${args.first}: ${r.stdout} ${r.stderr}');
  return '${r.stdout}${r.stderr}';
}

Future<String> enrollCode() async {
  final out = await serverCli(['enroll-code']);
  final m = RegExp(r'[A-HJKMNP-Z2-9]{5}-[A-HJKMNP-Z2-9]{5}').firstMatch(out);
  if (m == null) throw StateError('no code: $out');
  return m.group(0)!;
}

void check(bool ok, String what) {
  if (!ok) throw StateError(what);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the Windows app', (t) async {
    if (Platform.environment['GITHUB_ACTIONS'] != 'true') fail('Only for the CI runner.');
    T = t;
    outDir.createSync(recursive: true);
    // As the Windows build will run once Pro is on sale.
    ProService.fromPhoneForTests = true;
    await app_main.main();
    await settle(1500);

    await step('Data goes to the folder an update must not change', () async {
      final dir = (await getApplicationSupportDirectory()).path;
      note(dir);
      check(dir.toLowerCase().endsWith(r'\dev.sshsync\sshsync'), 'the data folder moved: $dir');
      check(File('$dir\\sshsync.db').existsSync(), 'no database in $dir');
    });

    await step('Create a vault', () async {
      await see(find.text('Create your vault'));
      // This runs as version 0.0.1, so the newest release would be offered
      // right after the unlock, over whatever the test does then.
      app.setSetting('update_check', false);
      await shot('onboarding');
      await enter('Master passphrase', master);
      await enter('Repeat passphrase', master);
      await tap(find.text('I understand it cannot be recovered'));
      await tap(find.widgetWithText(FilledButton, 'Create vault'));
      await until(() => app.unlocked, 'the vault');
      await settle(1000);
      await shot('empty-app');
    });

    await step('Secure storage keeps a value (DPAPI)', () async {
      await app.secure.write('ci_check', 'wärde ${'x' * 500}');
      check(await app.secure.read('ci_check') == 'wärde ${'x' * 500}', 'read back something else');
      await app.secure.write('ci_check', null);
      check(await app.secure.read('ci_check') == null, 'still there after deleting');
    });

    await step('Idle time and title bar calls answer', () async {
      final idle = await Native.idleSeconds();
      check(idle != null && idle >= 0, 'no idle time: $idle');
      // Nobody touches the runner, so to Windows it has been idle since it
      // started. Past 15 minutes the app would rightly lock under the test.
      note('idle for $idle s');
      app.setSetting('auto_lock_minutes', 0);
      await Native.setDarkTitleBar(true);
    });

    await step('RSA 4096 from Windows, checked and usable', () async {
      final sw = Stopwatch()..start();
      final n = await Native.generateRsa(4096);
      check(n != null, 'Windows made no key');
      note('made in ${sw.elapsedMilliseconds} ms');
      final k = Keys.rsaFromParts(bits: 4096, n: n!['n']!, e: n['e']!, d: n['d']!, p: n['p']!, q: n['q']!, comment: 'ci');
      check(Keys.import(k.privatePem).fingerprint == k.fingerprint, 'the key does not read back');
      final f = File('${outDir.path}\\ci_rsa')..writeAsStringSync(k.privatePem);
      final r = await Process.run('ssh-keygen', ['-l', '-f', f.path]);
      note('ssh-keygen: ${'${r.stdout}${r.stderr}'.trim()}');
      f.deleteSync();
    });

    await step('A copied secret stays out of clipboard history', () async {
      await Native.copySecret('s3cret-ünïcode');
      check((await Clipboard.getData(Clipboard.kTextPlain))?.text == 's3cret-ünïcode', 'not on the clipboard');
      final r = await Process.run('powershell', [
        '-NoProfile', '-STA', '-Command',
        r'Add-Type -AssemblyName System.Windows.Forms; [Windows.Forms.Clipboard]::GetDataObject().GetFormats($false) -join ","',
      ]);
      final formats = '${r.stdout}'.trim();
      note(formats);
      for (final f in ['ExcludeClipboardContentFromMonitorProcessing', 'CanIncludeInClipboardHistory', 'CanUploadToCloudClipboard']) {
        check(formats.contains(f), '$f is missing');
      }
      await Native.clearCopiedSecret();
      check(((await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '').isEmpty, 'still on the clipboard');
      // Something else copied meanwhile is left alone.
      await Native.copySecret('second');
      await Clipboard.setData(const ClipboardData(text: 'mine'));
      await Native.clearCopiedSecret();
      check((await Clipboard.getData(Clipboard.kTextPlain))?.text == 'mine', 'cleared what the user copied');
    });

    await step('Import from PuTTY, with a .ppk key', () async {
      final ppk = File('${Platform.environment['GITHUB_WORKSPACE']}\\tests\\windows\\putty_test.ppk').absolute.path;
      const root = r'HKCU\Software\SimonTatham\PuTTY\Sessions';
      Future<void> reg(String session, Map<String, (String, String)> v) async {
        for (final e in v.entries) {
          final r = await Process.run('reg', ['add', '$root\\$session', '/v', e.key, '/t', e.value.$1, '/d', e.value.$2, '/f']);
          check(r.exitCode == 0, 'reg: ${r.stderr}');
        }
      }

      await reg('My%20NAS', {
        'HostName': ('REG_SZ', '192.0.2.10'), 'PortNumber': ('REG_DWORD', '2222'),
        'Protocol': ('REG_SZ', 'ssh'), 'UserName': ('REG_SZ', 'admin'), 'PublicKeyFile': ('REG_SZ', ppk),
      });
      await reg('serial', {'HostName': ('REG_SZ', ''), 'PortNumber': ('REG_DWORD', '0'), 'Protocol': ('REG_SZ', 'serial')});
      await tap(find.byTooltip('Sort and import'));
      await tap(find.text('Import from PuTTY'));
      await until(() => app.hosts.any((h) => h.str('nickname') == 'My NAS'), 'the PuTTY session');
      final h = app.hosts.firstWhere((h) => h.str('nickname') == 'My NAS');
      check(h.integer('port') == 2222, 'port ${h.integer('port')}');
      final cred = app.store.get(h.get<String>('credential_id'))!;
      check(cred.get<String>('private_key') != null, 'the .ppk did not come along');
      check(app.hosts.length == 1, 'the serial session came along');
      await shot('putty-import');
    });

    await step('Save hosts and log in with a password', () async {
      final cred = app.store.put(RecordType.credential, {'label': 'tester', 'username': sshUser, 'password': sshPassword});
      final direct = app.store.put(RecordType.host, {
        'nickname': 'local', 'hostname': '127.0.0.1', 'port': 22, 'credential_id': cred,
        'forwards': [{'kind': 'L', 'bind_host': '127.0.0.1', 'bind_port': 18080, 'dest_host': '127.0.0.1', 'dest_port': 8080}],
      });
      app.store.put(RecordType.host, {
        'nickname': 'behind', 'hostname': 'localhost', 'port': 22, 'credential_id': cred, 'jump_host_id': direct,
      });
      await open('local');
      await shell('echo ONE-\$((40+2))', 'ONE-42');
      await shell('whoami', 'tester');
      check(session.forwards.isEmpty, 'a port forward runs without Pro');
      await shot('terminal');
    });

    await step('The keyboard: Ctrl+C interrupts, a selection copies', () async {
      Terms.of(session).focus.requestFocus();
      await settle(300);
      Terms.of(session).send('sleep 300\r');
      await settle(1500);
      Future<void> ctrl(LogicalKeyboardKey k) async {
        await T.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await T.sendKeyEvent(k);
        await T.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await settle(500);
      }

      await ctrl(LogicalKeyboardKey.keyC);
      await shell('echo TWO-\$((40+3))', 'TWO-43');
      Terms.of(session).selectAll();
      await ctrl(LogicalKeyboardKey.keyC);
      check(((await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '').contains('TWO-43'), 'the selection was not copied');
    });

    await step('Resizing the window reaches the shell', () async {
      final cols = Terms.of(session).terminal.viewWidth;
      await shell('echo COLS-\$(tput cols)', 'COLS-$cols');
    });

    await step('A jump host works', () async {
      final s = await open('behind');
      await shell('echo THREE-\$((40+4))', 'THREE-44', on: s);
    });

    await step('Free: split view, forwards and themes point to Pro', () async {
      await settle(3500); // let messages go
      await tap(find.byTooltip('Split view'));
      await see(find.text('Split view comes with Pro'));
      await shot('pro-screen');
      await tap(find.byType(BackButton));
      await tap(find.byTooltip('Settings'));
      await see(find.text('Terminal theme'));
      check(find.byType(ProBadge).evaluate().isNotEmpty, 'themes are not marked Pro');
      await shot('settings');
      await tap(find.byTooltip('Terminals'));
    });

    late String phoneKey;
    await step('Connect this PC to a server without Pro: it uploads once and waits', () async {
      await tap(find.byTooltip('Sync'));
      await tap(find.text('Connect to server'));
      await enter('Server address', syncUrl);
      await tap(find.text('Advanced'));
      await tap(find.text('Allow insecure LAN sync'));
      await enter('One-time enrollment code', await enrollCode());
      await tap(find.widgetWithText(FilledButton, 'Connect'));
      await until(() => app.sync.configured, 'the connection');
      await until(() => find.text('Connected, waiting for Pro').evaluate().isNotEmpty, 'the waiting state');
      await shot('waiting-for-pro');
      phoneKey = (await app.secure.read('sync_key'))!;
    });

    await step('Pro bought on the phone turns on here by itself', () async {
      // The phone: the same core code, joining with the sync key as it would.
      final crypto = await SodiumCrypto.load();
      final e = await HttpSyncApi.enroll(syncUrl, await enrollCode(), 'CI phone', 'android');
      final api = HttpSyncApi(syncUrl, e.token);
      final sk = SyncKey.parse(phoneKey);
      final slot = SyncKey.openKeyslot(crypto, sk, (await api.getKeyslot())!.blob);
      final vault = Vault(crypto);
      await vault.unlock(slot, master);
      final store = Store.memory(vault)..kvSet('keyslot', slot.encode());
      final phone = SyncEngine(store, api, syncKey: sk);
      Future<void> phoneSync() async {
        if (!await phone.syncOnce() && !await phone.syncOnce()) throw StateError('phone: ${phone.current.error}');
      }

      await phoneSync();
      check(store.list(RecordType.host).any((h) => h.str('nickname') == 'local'), 'the phone did not get the PC\'s hosts');
      store.put(RecordType.host, {'nickname': 'from phone', 'hostname': '192.0.2.7', 'port': 22});
      SharedPro.publish(store,
          Entitlement.fromPurchases(const [PurchaseRecord(ProCatalog.lifetimeId, PurchaseState.purchased)], DateTime.now()));
      await phoneSync();

      check(!app.hosts.any((h) => h.str('nickname') == 'from phone'), 'synced before Pro');
      await tap(find.text('Check now'));
      await until(() => app.pro.isPro, 'Pro');
      await until(() => app.hosts.any((h) => h.str('nickname') == 'from phone'), 'the phone\'s host');
      await see(find.text('Up to date'));
      await shot('pro-on');

      app.store.put(RecordType.host, {'nickname': 'from pc', 'hostname': '192.0.2.8', 'port': 22});
      await until(() => app.store.pendingCount == 0, 'the upload', seconds: 40);
      await phoneSync();
      check(store.list(RecordType.host).any((h) => h.str('nickname') == 'from pc'), 'the PC\'s change did not reach the phone');
      phone.dispose();
      api.close();
    });

    await step('Hosts suggested on the server wait for Add or Dismiss', () async {
      await serverCli(['suggest-host', '--name', 'Suggested NAS', '--address', '192.0.2.20', '--port', '2222', '--login', 'tester']);
      await serverCli(['suggest-host', '--name', 'Not mine', '--address', 'other.example']);
      await tap(find.byTooltip('Terminals'));
      await app.sync.syncNow();
      await see(find.text('2 new hosts'));
      await see(find.text('$sshUser@192.0.2.20:2222'));
      await see(find.text('tester (saved password)'));
      await shot('suggested-hosts');
      check(!app.hosts.any((h) => h.str('nickname') == 'Suggested NAS'), 'in the vault before a tap');
      await tap(find.widgetWithText(FilledButton, 'Add'));
      final nas = app.hosts.firstWhere((h) => h.str('nickname') == 'Suggested NAS', orElse: () => throw StateError('not added'));
      check(ConnectSpec.fromHost(app.store, nas).password == sshPassword, 'not linked to the saved login');
      await see(find.text('1 new host'));
      await tap(find.widgetWithText(TextButton, 'Dismiss'));
      await settle(1500);
      await shot('suggested-host-added');
      check(!app.hosts.any((h) => h.str('hostname') == 'other.example'), 'the dismissed one was added');
      final left = await serverCli(['suggested-hosts']);
      check(left.contains('No hosts are waiting'), 'still on the server: $left');
    });

    await step('With Pro, a port forward carries traffic and split view opens', () async {
      app.sessions.closeAll();
      await tap(find.byTooltip('Terminals'));
      await open('local');
      await until(() => session.forwards.any((f) => f.active), 'the forward: ${session.forwards.map((f) => f.error)}');
      final r = await http.get(Uri.parse('http://127.0.0.1:18080/healthz')).timeout(const Duration(seconds: 20));
      check(r.statusCode == 200, 'through the forward: ${r.statusCode}');
      await open('behind');
      await settle(500);
      await tap(find.byTooltip('Split view'));
      check(find.byType(TerminalPane).evaluate().length == 2, 'no second pane');
      await shot('split-view');
      await tap(find.byTooltip('Single view'));
    });

    await step('Backup restores into the vault', () async {
      final file = await Backup.export(app.store, 'backup-pass-2026');
      final n = await Backup.import(app.store, file, 'backup-pass-2026');
      check(n > 0, 'nothing in the backup');
    });

    await step('Exporting a private key asks for the passphrase again', () async {
      final cred = app.credentials.firstWhere((c) => c.str('private_key').isNotEmpty);
      final file = File('${outDir.path}\\exported.pem');
      saveFileForTests = (name, bytes) async {
        note('saved as $name');
        file.writeAsBytesSync(bytes);
        return true;
      };
      await tap(find.byTooltip('Vault'));
      await tap(find.text(cred.str('label')));
      await tap(find.text('Export private key'));
      await shot('export-key-warning');
      await tap(inDialog(find.text('Continue')));
      await enter('Master passphrase', 'not the passphrase');
      await tap(inDialog(find.text('Export')));
      await see(find.text('That passphrase is wrong.'));
      await shot('export-key-check');
      check(!file.existsSync(), 'exported with a wrong passphrase');
      await enter('Master passphrase', master);
      await tap(inDialog(find.text('Export')));
      await until(file.existsSync, 'the exported key');
      saveFileForTests = null;
      // Windows' own ssh-keygen reads it and finds the same public key.
      // It refuses a key that other users can read, as the CI folder lets them.
      await Process.run('icacls', [file.path, '/inheritance:r', '/grant:r', '${Platform.environment['USERNAME']}:F']);
      final r = await Process.run('ssh-keygen', ['-y', '-f', file.path]);
      file.deleteSync();
      final public = cred.str('public_key').split(' ').take(2).join(' ');
      check('${r.stdout}'.startsWith(public), 'not the same key: ${r.stdout}${r.stderr}');
      await tap(find.byType(BackButton));
      await tap(find.byTooltip('Terminals'));
    });

    await step('The updater reads GitHub, downloads and checks an installer', () async {
      final u = await Updater.check();
      note('newer than $appVersion on GitHub: ${u?.version ?? 'none'}');
      final base = 'https://github.com/${Updater.repo}/releases/download/windows-v0.1.0';
      const name = 'sshsync-setup-0.1.0.exe';
      final good = WindowsUpdate('0.1.0', name, Uri.parse('$base/$name'), Uri.parse('$base/$name.sha256'));
      final f = await Updater.download(good);
      note('${f.lengthSync()} bytes, checksum matches');
      // The wrong file for the checksum is refused and removed.
      final bad = WindowsUpdate('0.1.0', name, Uri.parse('$base/$name.sha256'), Uri.parse('$base/$name.sha256'));
      try {
        await Updater.download(bad);
        throw StateError('a wrong download was accepted');
      } on UpdateException catch (e) {
        note(e.message);
      }
      check(!f.existsSync(), 'the refused file was left behind');
      Updater.cleanUp();
    });

    await step('Lock from the keyboard, sessions keep running, unlock', () async {
      final open = app.sessions.activeCount;
      await T.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await T.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await T.sendKeyEvent(LogicalKeyboardKey.keyL);
      await T.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await T.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await until(() => !app.unlocked, 'the lock');
      await see(find.text('Vault locked'));
      await shot('locked');
      check(app.sessions.activeCount == open && open > 0, 'sessions ended with the lock');
      await enter('Master passphrase', master);
      await tap(find.widgetWithText(FilledButton, 'Unlock'));
      await until(() => app.unlocked, 'the unlock');
      await settle(800);
      await shell('echo FOUR-\$((40+5))', 'FOUR-45');
    });

    await step('The home VPN reaches a machine that is only at home', () async {
      Future<Map> home(String path, [Map? body]) async {
        final c = HttpClient();
        final r = await c.openUrl(body == null ? 'GET' : 'POST', Uri.parse('http://127.0.0.1:9200$path'));
        if (body != null) r.write(jsonEncode(body));
        final text = await utf8.decodeStream(await r.close());
        c.close();
        return jsonDecode(text) as Map;
      }

      final info = await home('/info');
      final k = app.vpn.engine.keys();
      await home('/peer', {'public_key': k.publicKey, 'address': '192.0.2.30'});
      final id = app.store.saveVpn(VpnConfig(
          name: 'Test home',
          endpoint: '127.0.0.1:${info['port']}',
          serverKey: info['public_key'] as String,
          publicKey: k.publicKey,
          privateKey: k.privateKey,
          addresses: const ['192.0.2.30/32'],
          networks: const ['192.0.2.0/24']));
      check(app.vpn.turnOn(id) == null, 'the setup was refused');
      final local = app.hosts.firstWhere((h) => h.str('nickname') == 'local');
      app.store.put(RecordType.host, {
        'nickname': 'at home', 'hostname': '192.0.2.1', 'port': 22, 'credential_id': local.get<String>('credential_id'),
      });
      final before = currentSession.value;
      final s = await open('at home');
      check(s.viaVpn, 'it did not go through the VPN');
      await shell('echo FIVE-\$((40+6))', 'FIVE-46', on: s);
      await shot('through-the-vpn');
      // The button over the hosts asks first, since this session needs it.
      await tap(find.text('VPN connected'));
      await see(find.text('Turn off the home VPN?'));
      await shot('vpn-off-question');
      await tap(inDialog(find.text('Cancel')));
      check(app.vpn.on && s.state == SessionState.connected, 'Cancel turned it off');
      await tap(find.text('VPN connected'));
      await tap(inDialog(find.text('Turn off')));
      await see(find.text('VPN off'));
      await until(() => s.state != SessionState.connected, 'the session to end');
      await shot('vpn-off');
      app.sessions.close(s);
      currentSession.value = before;
    });

    await step('Closing the window asks while sessions are open', () async {
      final answer = T.binding.handleRequestAppExit();
      await see(find.text('Close SSH Sync?'));
      await shot('close-question');
      await tap(inDialog(find.text('Cancel')));
      check((await answer).name == 'cancel', 'Cancel did not keep the app open');
    });

    // ignore: avoid_print
    print(jsonEncode({'failed': failed}));
    app.sessions.closeAll();
    app.sync.onLock();
    await settle(300);
    ProService.fromPhoneForTests = null;
    expect(failed, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 20)));
}
