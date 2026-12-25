// The home VPN's screens: making a setup, the switch, and what is said when
// another device takes over. The WireGuard part itself is a stand-in here.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshsync/main.dart';
import 'package:sshsync/services.dart';
import 'package:sshsync/theme.dart';
import 'package:sshsync/ui/dialogs.dart';
import 'package:sshsync/ui/hosts.dart';
import 'package:sshsync/ui/settings.dart';
import 'package:sshsync/ui/shell.dart';
import 'package:sshsync/ui/vpn.dart';
import 'package:sshsync_core/sshsync_core.dart';

String key(String letter) => base64.encode(utf8.encode(letter * 32));

class StandIn implements TunnelEngine {
  int made = 0;
  final fail = Completer<void>();
  @override
  Future<Tunnel> start(VpnConfig c, String endpoint, {required bool shared}) async {
    await fail.future;
    throw StateError('no');
  }

  @override
  ({String privateKey, String publicKey}) keys([String? p]) =>
      p != null ? (privateKey: p, publicKey: key('u')) : (privateKey: key('p'), publicKey: key('abcdefgh'[made++]));
}

void main() {
  late App app;
  late Directory dir;
  String? clipboard;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    App.vpnEngineForTests = StandIn();
    dir = Directory.systemTemp.createTempSync('sshsync_vpn');
    clipboard = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') clipboard = (call.arguments as Map)['text'] as String?;
      if (call.method == 'Clipboard.getData') return {'text': clipboard};
      return null;
    });
  });
  tearDown(() {
    App.vpnEngineForTests = null;
    app.vpn.dispose();
    dir.deleteSync(recursive: true);
  });

  Future<void> show(WidgetTester tester, Widget home, {Size size = const Size(400, 900)}) async {
    await tester.runAsync(() async {
      app = await App.start(DialogPrompts(navKey), directory: dir.path);
      await app.createVault('correct horse battery staple');
    });
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(navigatorKey: navKey, theme: appTheme(true), home: home));
    await tester.pumpAndSettle();
  }

  Finder field(String label) => find.ancestor(of: find.text(label), matching: find.byType(TextField));
  Future<void> fill(WidgetTester tester, String label, String value) async {
    await tester.ensureVisible(field(label));
    await tester.enterText(field(label), value);
    await tester.pump();
  }

  Future<void> tap(WidgetTester tester, Finder f) async {
    await tester.ensureVisible(f);
    await tester.pumpAndSettle();
    await tester.tap(f);
    await tester.pumpAndSettle();
  }

  testWidgets('a key made here: only the public half is shown, and it can wait for the router', (tester) async {
    await show(tester, const VpnScreen());
    expect(find.text('Off'), findsOneWidget);
    await tap(tester, find.text('Make a key here'));
    expect(find.text(key('a')), findsOneWidget);
    await tap(tester, find.text('Copy public key'));
    expect(clipboard, key('a'));
    await tap(tester, find.widgetWithText(FilledButton, 'Save'));
    // Saved, but not finished, so it isn't turned on.
    expect(app.vpn.on, isFalse);
    expect(find.textContaining("the router's public key is missing"), findsOneWidget);
    expect(app.store.vpns.single.privateKey, key('p'));

    // The switch leads to what is missing.
    await tap(tester, find.byType(Switch));
    expect(app.vpn.on, isFalse);
    expect(find.text('VPN setup'), findsOneWidget);

    // The router's details, as a configuration without a private key.
    clipboard = '[Interface]\nAddress = 192.0.2.2/32\nDNS = 192.0.2.1, lan.test\n'
        '[Peer]\nPublicKey = ${key('s')}\nAllowedIPs = 198.51.100.0/24\nEndpoint = home.example.com:51820\n';
    await tap(tester, find.text('Fill in from a configuration'));
    await tap(tester, find.text('Paste from the clipboard'));
    await tap(tester, find.widgetWithText(FilledButton, 'Save'));
    final c = app.store.vpns.single;
    expect((c.publicKey, c.privateKey, c.serverKey), (key('a'), key('p'), key('s')));
    expect(c.endpoint, 'home.example.com:51820');
    expect(c.domains, ['lan.test']);
    expect(c.networks, ['198.51.100.0/24']);
    await tap(tester, find.byType(Switch));
    expect(app.vpn.on, isTrue);
    expect(find.text('Used by this device'), findsOneWidget);
    await tap(tester, find.byType(Switch));
    expect(app.vpn.on, isFalse);
  });

  testWidgets('an imported configuration is turned on, and its private key never shown', (tester) async {
    await show(tester, const VpnScreen());
    clipboard = '[Interface]\nPrivateKey = ${key('q')}\nAddress = 192.0.2.2/32\n'
        '[Peer]\nPublicKey = ${key('s')}\nAllowedIPs = 0.0.0.0/0\nEndpoint = 203.0.113.9:51820\n';
    await tap(tester, find.text('Import a configuration'));
    await tap(tester, find.text('Paste from the clipboard'));
    expect(find.text(key('u')), findsOneWidget);
    expect(find.textContaining(key('q')), findsNothing);
    expect(tester.widget<TextField>(field('Networks')).controller!.text, VpnConfig.privateRanges.join(', '));
    await tap(tester, find.widgetWithText(FilledButton, 'Save'));
    expect(app.vpn.on, isTrue);
    expect(find.text('On'), findsOneWidget);
  });

  testWidgets('something else on the clipboard is refused', (tester) async {
    await show(tester, const VpnScreen());
    clipboard = 'hello';
    await tap(tester, find.text('Import a configuration'));
    await tester.tap(find.text('Paste from the clipboard'));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('That is not a WireGuard configuration.'), findsOneWidget);
    expect(app.store.vpns, isEmpty);
    await tester.pumpAndSettle(const Duration(seconds: 5));
  });

  testWidgets('typing mistakes are named', (tester) async {
    await show(tester, const VpnScreen());
    await tap(tester, find.text('Make a key here'));
    for (final (label, bad, says) in [
      ('Router address and port', 'home', 'needs a name or number and a port'),
      ("Router's public key", 'abc', 'is not a WireGuard key'),
      ("Router's public key", key('a'), "this device's own public key"),
      ('Address of this device in the VPN', 'x', 'is not an IP address'),
      ('Networks', '0.0.0.0/0', 'Name your own networks'),
      ('DNS servers (optional)', 'dns.example.com', 'have to be IP addresses'),
    ]) {
      await fill(tester, label, bad);
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pump();
      expect(find.textContaining(says), findsOneWidget, reason: '$label: $bad');
      expect(app.store.vpns, isEmpty);
      await fill(tester, label, '');
    }
  });

  testWidgets('another device took over: shown above the hosts, with a way back', (tester) async {
    await show(tester, Scaffold(body: Builder(builder: (_) => ListenableBuilder(listenable: App.i, builder: (_, _) => HostsPane(onConnected: () {})))));
    final id = app.store.saveVpn(VpnConfig(
        name: 'Home', endpoint: '203.0.113.9:1', serverKey: key('s'), publicKey: key('u'), privateKey: key('p'),
        addresses: const ['192.0.2.2/32'], networks: const ['198.51.100.0/24']));
    app.vpn.turnOn(id);
    await tester.pumpAndSettle();
    expect(find.byType(TextButton), findsNothing);
    app.vpn.pauseForTests('The home VPN is now in use on PC.');
    await tester.pumpAndSettle();
    expect(find.text('The home VPN is now in use on PC.'), findsOneWidget);
    await tester.tap(find.text('Turn on'));
    await tester.pumpAndSettle();
    expect(app.vpn.paused, isNull);
    expect(find.text('The home VPN is now in use on PC.'), findsNothing);
  });

  for (final (what, size) in [('phone', const Size(360, 800)), ('wide window', const Size(1200, 800))]) {
    testWidgets('the button over the hosts, $what', (tester) async {
      await show(tester, const AppShell(), size: size);
      // Nothing set up yet: it leads to where that is done.
      await tap(tester, find.text('VPN off'));
      expect(find.text('Make a key here'), findsOneWidget);
      navKey.currentState!.pop();
      await tester.pumpAndSettle(const Duration(seconds: 5));

      app.store.saveVpn(VpnConfig(
          name: 'Home', endpoint: '203.0.113.9:1', serverKey: key('s'), publicKey: key('u'), privateKey: key('p'),
          addresses: const ['192.0.2.2/32'], networks: const ['198.51.100.0/24']));
      await tap(tester, find.text('VPN off'));
      expect(app.vpn.on, isTrue);
      expect(find.text('VPN on'), findsOneWidget);
      await tap(tester, find.text('VPN on'));
      expect(app.vpn.on, isFalse);
      await tap(tester, find.text('VPN off'));

      // A host at home is opened, and home can't be reached.
      late Future<Object?> attempt;
      await tester.runAsync(() async {
        attempt = app.vpn.dial('198.51.100.5', 22).then<Object?>((_) => null, onError: (Object e) => e);
        await Future<void>.delayed(const Duration(milliseconds: 300));
      });
      await tester.pump();
      expect(find.text('VPN connecting'), findsOneWidget);
      (app.vpn.engine as StandIn).fail.complete();
      await tester.runAsync(() => attempt);
      await tester.pumpAndSettle();
      expect(find.text('VPN failed'), findsOneWidget);

      app.vpn.pauseForTests('In use on PC.');
      await tester.pumpAndSettle();
      await tap(tester, find.text('VPN paused'));
      expect(app.vpn.paused, isNull);
      expect(find.text('VPN on'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('settings has the switch, and without a setup it leads to one', (tester) async {
    await show(tester, const SettingsScreen(), size: const Size(400, 5000));
    expect(find.text('Home VPN: Off'), findsOneWidget);
    await tap(tester, find.descendant(of: find.widgetWithText(ListTile, 'Home VPN: Off'), matching: find.byType(Switch)));
    expect(find.text('Make a key here'), findsOneWidget);
    await tester.pumpAndSettle(const Duration(seconds: 5));
  });

  testWidgets('a host can be set to always or never use it', (tester) async {
    await show(tester, const VpnScreen(), size: const Size(500, 3000));
    app.store.saveVpn(VpnConfig(name: 'Home', publicKey: key('u'), privateKey: key('p')));
    final host = app.store.put(RecordType.host, {'nickname': 'nas', 'hostname': '198.51.100.5', 'port': 22});
    navKey.currentState!.push(MaterialPageRoute<void>(builder: (_) => HostEditor(host: app.store.get(host))));
    await tester.pumpAndSettle();
    await tap(tester, find.text('Automatic: when away from home'));
    await tester.tap(find.text('Never').last);
    await tester.pumpAndSettle();
    await tap(tester, find.text('Save'));
    expect(ConnectSpec.fromHost(app.store, app.store.get(host)!).vpn, VpnUse.never);
  });
}
