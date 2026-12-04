// Renders the Google Play screenshots from the real app screens with demo
// data. Skipped in normal test runs. To make them:
//
//   cd app && SCREENSHOTS=../store/graphics/screenshots flutter test test/store_screenshots_test.dart
//
// Every host, key and line of terminal output below is made up. The
// terminal is fed text directly: no server is contacted.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshsync/main.dart';
import 'package:sshsync/services.dart';
import 'package:sshsync/ui/dialogs.dart';
import 'package:sshsync/ui/hosts.dart';
import 'package:sshsync/ui/terminal.dart';
import 'package:sshsync/ui/vault.dart';
import 'package:sshsync_core/sshsync_core.dart';

final outDir = Platform.environment['SCREENSHOTS'];

class Device {
  final String name;
  final Size pixels;
  final double ratio;
  final bool touch;
  const Device(this.name, this.pixels, this.ratio, {this.touch = true});
}

// Play: phone screenshots 9:16, tablets 16:10, each side 320 to 3840 px.
const phone = Device('phone', Size(1080, 1920), 2.625);
const tablet7 = Device('tablet7', Size(1920, 1200), 2.0);
const tablet10 = Device('tablet10', Size(2560, 1600), 2.0);

late Map<String, String> ids;

Future<void> loadFonts() async {
  Future<void> family(String name, List<String> files) async {
    final loader = FontLoader(name);
    for (final f in files) {
      loader.addFont(rootBundle.load(f));
    }
    await loader.load();
  }

  await family('Inter', ['assets/fonts/Inter.ttf']);
  await family('JetBrainsMono', ['assets/fonts/JetBrainsMono-Regular.ttf', 'assets/fonts/JetBrainsMono-Bold.ttf']);
  await family('MaterialIcons', ['fonts/MaterialIcons-Regular.otf']);
}

/// Hosts, groups and logins a home-lab user might have.
Future<void> seed(App app) async {
  final s = app.store;
  final key = Keys.generateEd25519(app.crypto, comment: 'pixel-9');
  final keyCred = s.put(RecordType.credential, {
    'label': 'Ed25519 · pixel-9',
    'username': 'sam',
    'private_key': key.privatePem,
    'public_key': key.publicLine,
    'key_type': key.type,
    'key_fingerprint': key.fingerprint,
  });
  final rootCred = s.put(RecordType.credential, {
    'label': 'Router admin',
    'username': 'admin',
    'password': 'demo-only',
  });
  final deployCred = s.put(RecordType.credential, {
    'label': 'deploy',
    'username': 'deploy',
    'prompt_password': true,
  });
  final home = s.put(RecordType.group, {'name': 'Home lab'});
  final cloud = s.put(RecordType.group, {'name': 'Cloud'});
  final now = DateTime.now().millisecondsSinceEpoch;
  String host(String nick, String hostname, String cred, String? group,
      {String? color, bool pinned = false, String? jump, int agoMinutes = 0, List<Map<String, dynamic>> forwards = const [], List<String> tags = const []}) {
    final id = s.put(RecordType.host, {
      'nickname': nick,
      'hostname': hostname,
      'port': 22,
      'credential_id': cred,
      'jump_host_id': jump,
      'auth_order': AuthOrder.keyThenPassword,
      'group_id': group,
      'tags': tags,
      'color': color,
      'pinned': pinned,
      'notes': '',
      'keepalive': 0,
      'startup_command': '',
      'encoding': 'utf8',
      'forwards': forwards,
      'legacy_algorithms': false,
      'auto_reconnect': true,
    });
    if (agoMinutes > 0) {
      s.kvSetJson('hoststate:$id', {'status': 'connected', 'last_connected_at': now - agoMinutes * 60000}, notify: false);
    }
    return id;
  }

  final bastion = host('bastion', 'bastion.example.net', keyCred, cloud, color: 'purple', agoMinutes: 60 * 26);
  ids = {
    'nas': host('nas', '192.168.1.20', keyCred, home, color: 'green', pinned: true, agoMinutes: 12, tags: ['storage'], forwards: [
      {'kind': 'L', 'bind_host': '127.0.0.1', 'bind_port': 8080, 'dest_host': '127.0.0.1', 'dest_port': 80},
    ]),
    'pi': host('pi-hole', '192.168.1.2', keyCred, home, color: 'blue', agoMinutes: 60 * 3),
    'router': host('router', '192.168.1.1', rootCred, home, color: 'orange', agoMinutes: 60 * 24 * 4),
    'media': host('media-server', 'media.lan', keyCred, home, agoMinutes: 60 * 50),
    'bastion': bastion,
    'web': host('web-01', '10.0.2.11', deployCred, cloud, color: 'red', jump: bastion, agoMinutes: 60 * 5, forwards: [
      {'kind': 'L', 'bind_host': '127.0.0.1', 'bind_port': 5432, 'dest_host': 'db.internal', 'dest_port': 5432},
      {'kind': 'D', 'bind_host': '127.0.0.1', 'bind_port': 1080, 'dest_host': '', 'dest_port': 0},
    ]),
    'db': host('db-01', '10.0.2.21', deployCred, cloud, jump: bastion, agoMinutes: 60 * 24 * 9),
  };
}

const _g = '\x1b[32m', _b = '\x1b[34m', _y = '\x1b[33m', _c = '\x1b[36m', _d = '\x1b[2m', _bo = '\x1b[1m', _r = '\x1b[0m';
String prompt(String host, String dir) => '$_bo${_g}sam@$host$_r:$_bo$_b$dir$_r\$ ';

/// Wide terminals (tablets).
String nasSession() {
  final b = StringBuffer();
  b.write('Linux nas 6.12.0-amd64 #1 SMP x86_64\r\n');
  b.write('Last login: Thu Dec  3 21:14:02 2026 from 192.168.1.50\r\n\r\n');
  b.write('${prompt('nas', '~')}uptime\r\n');
  b.write(' 09:41:07 up 37 days,  4:12,  1 user,  load average: 0.18, 0.22, 0.19\r\n');
  b.write('${prompt('nas', '~')}df -h /srv\r\n');
  b.write('Filesystem      Size  Used Avail Use% Mounted on\r\n');
  b.write('/dev/md0        7.3T  4.1T  3.2T  57% /srv\r\n');
  b.write('${prompt('nas', '~')}docker ps --format "table {{.Names}}\\t{{.Status}}"\r\n');
  b.write('NAMES           STATUS\r\n');
  for (final (n, st) in [
    ('jellyfin', 'Up 6 days'),
    ('nextcloud', 'Up 6 days'),
    ('postgres', 'Up 6 days (healthy)'),
    ('home-assistant', 'Up 2 days'),
    ('syncthing', 'Up 6 days'),
  ]) {
    b.write('${n.padRight(16)}$_g$st$_r\r\n');
  }
  b.write('${prompt('nas', '~')}ls /srv\r\n');
  b.write('$_b${_bo}backups$_r  $_b${_bo}media$_r  $_b${_bo}photos$_r  $_c${_bo}shared$_r  ${_y}notes.txt$_r\r\n');
  b.write('${prompt('nas', '~')}tail -3 /var/log/backup.log\r\n');
  b.write('${_d}2026-12-04 03:15:02$_r snapshot ${_g}ok$_r  photos     +214 files\r\n');
  b.write('${_d}2026-12-04 03:16:40$_r snapshot ${_g}ok$_r  documents  +18 files\r\n');
  b.write('${_d}2026-12-04 03:16:41$_r prune    ${_g}ok$_r  kept 30 daily, 12 monthly\r\n');
  b.write(prompt('nas', '~'));
  return b.toString();
}

/// Narrow terminals (phones, about 48 columns): short lines that do not wrap.
String nasSessionNarrow() {
  final b = StringBuffer();
  b.write('Last login: Thu Dec  3 21:14 from 192.168.1.50\r\n');
  b.write('${prompt('nas', '~')}uptime -p\r\n');
  b.write('up 5 weeks, 2 days, 4 hours\r\n');
  b.write('${prompt('nas', '~')}systemctl is-active smbd nginx\r\n');
  b.write('${_g}active$_r\r\n${_g}active$_r\r\n');
  b.write('${prompt('nas', '~')}ls /srv\r\n');
  b.write('$_b${_bo}backups$_r  $_b${_bo}media$_r  $_b${_bo}photos$_r  $_c${_bo}shared$_r\r\n');
  b.write('${prompt('nas', '~')}tail -4 /var/log/backup.log\r\n');
  b.write('${_d}03:15:02$_r photos     ${_g}ok$_r  +214 files\r\n');
  b.write('${_d}03:16:40$_r documents  ${_g}ok$_r  +18 files\r\n');
  b.write('${_d}03:16:41$_r configs    ${_g}ok$_r  +3 files\r\n');
  b.write('${_d}03:16:41$_r prune      ${_g}ok$_r  kept 30 daily\r\n');
  b.write('${prompt('nas', '~')}cd infra && git log --oneline -3\r\n');
  b.write('${_y}4f2a9c1$_r Back up Home Assistant nightly\r\n');
  b.write('${_y}9b07e3d$_r Move Jellyfin to the new disk\r\n');
  b.write('${_y}c1d88a0$_r Add Syncthing\r\n');
  b.write('${prompt('nas', '~/infra')}docker compose ps --services\r\n');
  for (final n in ['jellyfin', 'nextcloud', 'postgres', 'syncthing']) {
    b.write('$n\r\n');
  }
  b.write(prompt('nas', '~/infra'));
  return b.toString();
}

Future<void> shot(WidgetTester tester, String name) async {
  await tester.pumpAndSettle(const Duration(milliseconds: 100));
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(const ValueKey('shot')));
  final ratio = tester.view.devicePixelRatio;
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: ratio);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    final file = File('$outDir/$name.png');
    file.parent.createSync(recursive: true);
    await file.writeAsBytes(bytes!.buffer.asUint8List());
  });
}

Future<void> launch(WidgetTester tester, Device d) async {
  tester.view.physicalSize = d.pixels;
  tester.view.devicePixelRatio = d.ratio;
  addTearDown(tester.view.reset);
  touchLayoutOverride = d.touch;
  App.i.sessions.closeAll();
  await tester.pumpWidget(const RepaintBoundary(key: ValueKey('shot'), child: SshSyncApp()));
  await tester.pumpAndSettle();
}

/// Opens a session that is never connected and shows [text] once the
/// terminal has its real size, so nothing is reflowed or cut off.
Future<TerminalSession> openDemoSession(WidgetTester tester, String hostKey, String text) async {
  final app = App.i;
  final host = app.store.get(ids[hostKey])!;
  final spec = ConnectSpec.fromHost(app.store, host);
  final s = app.sessions.open(spec, hostId: host.id, connect: false);
  s.state = SessionState.connected;
  app.touch();
  await tester.pumpAndSettle();
  Terms.of(s).terminal.write(text);
  return s;
}

void main() {
  final skip = outDir == null ? 'set SCREENSHOTS=<dir> to render the store screenshots' : null;

  setUpAll(() async {
    if (skip != null) return;
    TestWidgetsFlutterBinding.ensureInitialized();
    await loadFonts();
    final dir = Directory.systemTemp.createTempSync('sshsync-shots');
    final app = await App.start(DialogPrompts(navKey), directory: dir.path);
    await app.createVault('correct horse battery staple');
    await seed(app);
  });

  for (final d in [phone, tablet7, tablet10]) {
    final wide = d != phone;
    var n = 0;
    String name(String what) => '${d.name}-${++n}-$what';

    testWidgets('${d.name}: hosts and terminal', (tester) async {
      await launch(tester, d);
      if (wide) {
        // Wide layout: the host list beside an open terminal.
        await openDemoSession(tester, 'web', prompt('web-01', '~'));
        await openDemoSession(tester, 'nas', nasSession());
        await tester.tap(find.text('nas').first);
      }
      await shot(tester, name('hosts'));
    }, skip: skip != null);

    if (!wide) {
      testWidgets('${d.name}: terminal', (tester) async {
        await launch(tester, d);
        await tester.tap(find.text('Sessions'));
        await tester.pumpAndSettle();
        await openDemoSession(tester, 'nas', nasSessionNarrow());
        await shot(tester, name('terminal'));
      }, skip: skip != null);
    }

    testWidgets('${d.name}: host editor', (tester) async {
      await launch(tester, d);
      navKey.currentState!.push(MaterialPageRoute<void>(builder: (_) => HostEditor(host: App.i.store.get(ids['web']))));
      await tester.pumpAndSettle();
      // Scroll so the jump host and the port forwards show.
      await tester.scrollUntilVisible(find.text('Connect via (jump host)'), 200, scrollable: find.byType(Scrollable).first);
      await Scrollable.ensureVisible(tester.element(find.text('CONNECTION')));
      await tester.pumpAndSettle();
      if (!wide) await tester.scrollUntilVisible(find.text('Add forward'), 200, scrollable: find.byType(Scrollable).first);
      await shot(tester, name('host'));
    }, skip: skip != null);

    testWidgets('${d.name}: key', (tester) async {
      await launch(tester, d);
      final key = App.i.credentials.firstWhere((c) => c.get<String>('public_key') != null);
      navKey.currentState!.push(MaterialPageRoute<void>(builder: (_) => CredentialEditor(credential: key)));
      await shot(tester, name('key'));
    }, skip: skip != null);

    testWidgets('${d.name}: vault', (tester) async {
      await launch(tester, d);
      await tester.tap(find.byIcon(Icons.key_outlined).first);
      await shot(tester, name('vault'));
    }, skip: skip != null);
  }
}
