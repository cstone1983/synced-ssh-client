// The home VPN on a real Android system: the app makes a key, the far end
// (packages/homevpn/go/testhome, on the CI runner) is told about it, and SSH
// reaches the test server at an address that exists only inside the VPN.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sshsync/main.dart' as app_main;
import 'package:sshsync_core/sshsync_core.dart';

import 'support.dart';

const pass = 'Home-Vpn-Pass-2026';
const homeUrl = 'http://$runner:9200';

/// Inside the VPN only: a documentation address.
const machine = '192.0.2.1';

Future<Map<String, dynamic>> home(String path, [Map<String, Object>? body]) async {
  final c = HttpClient();
  try {
    final r = await c.openUrl(body == null ? 'GET' : 'POST', Uri.parse('$homeUrl$path'));
    if (body != null) r.write(jsonEncode(body));
    final res = await r.close();
    check(res.statusCode == 200, 'the far end said ${res.statusCode} to $path');
    return jsonDecode(await utf8.decodeStream(res)) as Map<String, dynamic>;
  } finally {
    c.close();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('home vpn', (t) async {
    T = t;
    await Report.init('vpn');
    beginRun();
    try {
      await app_main.main();
      await settle(2000);
      await vpnChecks();
    } finally {
      endRun();
      await Report.flush();
    }
  }, timeout: const Timeout(Duration(minutes: 20)));
}

Future<TerminalSession> open(String nickname) async {
  final s = app.connect(app.hosts.firstWhere((h) => h.str('nickname') == nickname));
  await waitUntil(() {
    if (find.text('Trust and connect').evaluate().isNotEmpty) app_main.navKey.currentState?.pop(true);
    return s.state == SessionState.connected;
  }, '$nickname to connect (${s.error})', timeout: const Duration(seconds: 60));
  return s;
}

Future<void> says(TerminalSession s, String command, String expected) async {
  term(s).terminal.textInput(command);
  await enterKey(s);
  await waitUntil(() => screen(s).contains(expected), '"$expected" after "$command"');
}

Future<void> vpnChecks() async {
  const area = 'Home VPN';
  late Map<String, dynamic> info;

  await step(area, 'Create a vault', () async {
    info = await home('/info');
    // Otherwise the first session brings up Android's question, and an app
    // behind it can't read the clipboard.
    await adbShell('pm grant dev.sshsync.sshsync.dev android.permission.POST_NOTIFICATIONS');
    await waitFor(find.text('Create your vault'), timeout: const Duration(seconds: 60));
    await enterField('Master passphrase', pass);
    await enterField('Repeat passphrase', pass);
    await tap(find.text('I understand it cannot be recovered'));
    await tap(find.widgetWithText(FilledButton, 'Create vault'), settleMs: 300);
    await waitFor(find.text('Hosts'), timeout: const Duration(seconds: 60));
    final cred = app.store.put(RecordType.credential, {'label': 'tester', 'username': sshUser, 'password': sshPassword});
    app.store.put(RecordType.host, {'nickname': 'at home', 'hostname': machine, 'port': 22, 'credential_id': cred});
  });
  const vault = ['Create a vault'];

  await step(area, 'Make a key and fill in the router', () async {
    await tap(tip('Settings'));
    await tap(textHas('Home VPN: Off'));
    await waitFor(find.text('Make a key here'));
    await shot('vpn empty');
    await tap(find.text('Make a key here'));
    await waitFor(find.text('Copy public key'));
    final public = (find.byType(SelectableText).evaluate().first.widget as SelectableText).data!;
    check(VpnConfig.isKey(public), 'the public key on screen is not a key');
    await home('/peer', {'public_key': public, 'address': '192.0.2.20'});
    await enterField('Address of this device in the VPN', '192.0.2.20/32');
    await enterField('Router address and port', '$runner:${info['port']}');
    await enterField("Router's public key", info['public_key'] as String);
    await enterField('Networks', '192.0.2.0/24');
    await enterField('DNS servers (optional)', machine);
    await shot('vpn setup');
    await tap(find.widgetWithText(FilledButton, 'Save'));
    await waitFor(find.text('On'));
    check(app.vpn.on && !app.vpn.up, 'the VPN should be on, and down until it is needed');
    await shot('vpn on');
    await back();
    await back();
  }, needs: vault);
  const ready = ['Make a key and fill in the router'];

  await step(area, 'SSH to a machine that only exists at home', () async {
    final sw = Stopwatch()..start();
    final s = await open('at home');
    note('connected through the VPN in ${sw.elapsedMilliseconds} ms');
    check(s.viaVpn, 'it did not go through the VPN');
    await says(s, 'echo ONE-\$((40+2))', 'ONE-42');
    await says(s, r'seq 1 20000 | md5sum; echo TWO-$((40+3))', 'TWO-43');
    await nav('Hosts');
    await waitFor(find.text('VPN connected'));
    await shot('vpn button connected');
    await nav('Sessions');
    await shot('session through the vpn');
    check(app.vpn.connected, 'the VPN does not say it is connected');
  }, needs: ready);

  await step(area, 'A big transfer comes through whole', () async {
    final s = app.sessions.sessions.first;
    final sw = Stopwatch()..start();
    final data = await s.client!.run('head -c 20000000 /dev/zero');
    check(data.length == 20000000, 'got ${data.length} bytes');
    note('20 MB in ${sw.elapsedMilliseconds} ms');
  }, needs: ready);

  await step(area, 'The session lives through a lock, and the keys leave after it', () async {
    app.lock();
    await settle(1500);
    final s = app.sessions.sessions.first;
    check(s.state == SessionState.connected && app.vpn.up, 'the lock ended the session or the VPN');
    s.disconnect();
    await waitUntil(() => !app.vpn.up, 'the VPN to go down');
    await enterField('Master passphrase', pass);
    await tap(find.widgetWithText(FilledButton, 'Unlock'));
    await waitUntil(() => app.unlocked, 'the unlock', timeout: const Duration(seconds: 60));
    app.sessions.closeAll();
  }, needs: ready);

  await step(area, 'Turned off, home is out of reach', () async {
    await nav('Hosts');
    await shot('vpn button on');
    await tap(find.text('VPN on'));
    await waitFor(find.text('VPN off'));
    check(!app.vpn.on, 'the button did not turn it off');
    final s = app.connect(app.hosts.first);
    await waitUntil(() => s.state == SessionState.disconnected, 'the attempt to fail', timeout: const Duration(seconds: 40));
    check((s.error ?? '').contains('Could not reach'), '${s.error}');
    app.sessions.closeAll();
  }, needs: ready);

  await step(area, 'A router that does not know this device: said plainly', () async {
    final id = app.vpn.chosen!.id;
    await home('/peer', {'public_key': app.store.vpn(id)!.publicKey, 'address': '', 'remove': true});
    app.vpn.turnOn(id);
    final s = app.connect(app.hosts.first);
    await waitUntil(() => s.state == SessionState.disconnected, 'the attempt to fail', timeout: const Duration(seconds: 40));
    check((s.error ?? '').contains('home VPN does not answer'), '${s.error}');
    app.sessions.closeAll();
    await nav('Hosts');
    await waitFor(find.text('VPN failed'));
    await shot('vpn button failed');
  }, needs: ready);

  await step(area, 'Import a configuration the router made', () async {
    final k = app.vpn.engine.keys();
    await home('/peer', {'public_key': k.publicKey, 'address': '192.0.2.21'});
    await Clipboard.setData(ClipboardData(text: '''
[Interface]
PrivateKey = ${k.privateKey}
Address = 192.0.2.21/32
DNS = $machine

[Peer]
PublicKey = ${info['public_key']}
AllowedIPs = 192.0.2.0/24
Endpoint = $runner:${info['port']}
'''));
    app.vpn.turnOff();
    await nav('Hosts');
    await tap(tip('Settings'));
    await tap(textHas('Home VPN: Off'));
    await tap(find.text('Import a configuration'));
    await tap(find.text('Paste from the clipboard'));
    await waitFor(find.text('Copy public key'));
    check(find.text(k.publicKey).evaluate().isNotEmpty, 'its public key is not shown');
    check(find.textContaining(k.privateKey).evaluate().isEmpty, 'the private key is on screen');
    await tap(find.widgetWithText(FilledButton, 'Save'));
    await waitUntil(() => app.vpn.on, 'the VPN to be on');
    await shot('vpn two setups');
    await back();
    await back();
    final s = await open('at home');
    check(s.viaVpn, 'it did not go through the VPN');
    await says(s, 'echo THREE-\$((40+4))', 'THREE-44');
    app.sessions.closeAll();
  }, needs: ready);

  await step(area, 'A name that only home knows', () async {
    final host = app.hosts.first;
    app.store.update(host.id, {'hostname': 'box.home.test'});
    final s = await open('at home');
    check(s.viaVpn, 'it did not go through the VPN');
    app.sessions.closeAll();
  }, needs: ['Import a configuration the router made']);
}
