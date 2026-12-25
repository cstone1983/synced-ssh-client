// The native library through its Dart side, against go/testhome: the far end
// of the VPN in a process of its own.
import 'dart:convert';
import 'dart:io';

import 'package:homevpn/homevpn.dart';
import 'package:sshsync_core/sshsync_core.dart';
import 'package:test/test.dart';

const engine = NativeTunnelEngine();

void main() {
  late Process home;
  late ServerSocket echo;
  late HttpServer web;
  late String serverKey, pin;
  const udp = 51987, control = 9287;

  Future<Object?> ask(String path, [Map<String, Object>? body]) async {
    final c = HttpClient();
    try {
      final r = await c.openUrl(body == null ? 'GET' : 'POST', Uri.parse('http://127.0.0.1:$control$path'));
      if (body != null) r.write(jsonEncode(body));
      return jsonDecode(await utf8.decodeStream(await r.close()));
    } finally {
      c.close();
    }
  }

  setUpAll(() async {
    echo = await ServerSocket.bind('127.0.0.1', 0);
    echo.listen((s) => s.addStream(s).then((_) => s.close(), onError: (_) => s.destroy()));
    final tmp = Directory.systemTemp.createTempSync('homevpn').path;
    String openssl(List<String> args) {
      final r = Process.runSync('openssl', args);
      if (r.exitCode != 0) fail('${r.stderr}');
      return '${r.stdout}';
    }

    openssl([
      'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2', '-subj', '/CN=homevpn-test', //
      '-addext', 'subjectAltName=IP:192.0.2.1', '-keyout', '$tmp/key.pem', '-out', '$tmp/cert.pem',
    ]);
    pin = openssl(['x509', '-in', '$tmp/cert.pem', '-noout', '-fingerprint', '-sha256']).split('=').last.trim();
    final tls = SecurityContext()
      ..useCertificateChain('$tmp/cert.pem')
      ..usePrivateKey('$tmp/key.pem');
    web = await HttpServer.bindSecure('127.0.0.1', 0, tls);
    web.listen((r) => r.response
      ..write('hello from home')
      ..close());
    var exe = Platform.environment['HOMEVPN_TESTHOME'];
    if (exe == null) {
      exe = '$tmp/testhome${Platform.isWindows ? '.exe' : ''}';
      final built = Process.runSync('go', ['build', '-o', exe, './testhome'], workingDirectory: 'go');
      if (built.exitCode != 0) fail('${built.stderr}');
    }
    home = await Process.start(exe, [
      '-udp', '$udp', '-control', '127.0.0.1:$control', '-map', '7=127.0.0.1:${echo.port},443=127.0.0.1:${web.port}',
    ]);
    home.stderr.transform(utf8.decoder).listen(printOnFailure);
    for (var i = 0; ; i++) {
      try {
        serverKey = (await ask('/info') as Map)['public_key'] as String;
        break;
      } on SocketException {
        if (i > 100) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });
  tearDownAll(() async {
    home.kill();
    await echo.close();
    await web.close(force: true);
  });

  var last = 9;
  Future<VpnConfig> device({bool known = true}) async {
    final k = engine.keys(), address = '192.0.2.${++last}';
    if (known) await ask('/peer', {'public_key': k.publicKey, 'address': address});
    return VpnConfig(
        privateKey: k.privateKey,
        publicKey: k.publicKey,
        serverKey: serverKey,
        endpoint: '127.0.0.1:$udp',
        addresses: ['$address/32'],
        networks: const ['192.0.2.0/24'],
        dns: const ['192.0.2.1']);
  }

  Future<Tunnel> up(VpnConfig c) async {
    final t = await engine.start(c, c.endpoint, shared: false);
    addTearDown(t.stop);
    return t;
  }

  test('keys belong together', () {
    final k = engine.keys();
    expect(VpnConfig.isKey(k.privateKey) && VpnConfig.isKey(k.publicKey), isTrue);
    expect(engine.keys(k.privateKey), k);
    expect(engine.keys().privateKey, isNot(k.privateKey));
    expect(() => engine.keys('nonsense'), throwsA(isA<TunnelDialException>()));
  });

  test('a connection carries data both ways, by address and by name', () async {
    final t = await up(await device());
    for (final host in ['192.0.2.1', 'box.home.test']) {
      final s = await t.dial(host, 7);
      final big = List.generate(300000, (i) => i & 0xff);
      final back = s.fold<List<int>>([], (all, d) => all..addAll(d));
      s.add(big);
      await s.flush();
      await s.close();
      expect(await back, big);
    }
    final st = t.status;
    expect(st.handshake, isNotNull);
    expect(st.taken, isFalse);
  });

  test('says what went wrong', () async {
    final t = await up(await device());
    Future<String> why(String host, int port) =>
        t.dial(host, port).then((_) => 'connected', onError: (Object e) => (e as TunnelDialException).why);
    expect(await why('192.0.2.1', 9), 'refused');
    expect(await why('nobody.home.test', 7), 'name');
    t.stop();
    expect(await why('192.0.2.1', 7), 'closed');
    expect(t.status.open, 0);
  });

  test('a device the router does not know hears nothing', () async {
    final t = await up(await device(known: false));
    await expectLater(t.dial('192.0.2.1', 7),
        throwsA(isA<TunnelDialException>().having((e) => e.why, 'why', 'no_answer')));
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('stopping ends open connections', () async {
    final t = await up(await device());
    final s = await t.dial('192.0.2.1', 7);
    expect(t.status.open, 1);
    final ended = s.drain<void>().catchError((_) {});
    t.stop();
    await ended.timeout(const Duration(seconds: 5));
  });

  test('sync over https, with its certificate checked', () async {
    final t = await up(await device());
    final pinned = HttpSyncApi.clientThrough(t.dial, pin: pin);
    addTearDown(pinned.close);
    // Twice, to use the connection again.
    for (var i = 0; i < 2; i++) {
      expect((await pinned.get(Uri.parse('https://192.0.2.1/x'))).body, 'hello from home');
    }
    final plain = HttpSyncApi.clientThrough(t.dial);
    addTearDown(plain.close);
    await expectLater(plain.get(Uri.parse('https://192.0.2.1/x')), throwsA(isA<HandshakeException>()));
  });

  test('refuses bad settings without repeating the key', () async {
    final c = (await device()).copyWith(mtu: 9);
    await expectLater(engine.start(c, c.endpoint, shared: false),
        throwsA(predicate((e) => e is TunnelDialException && !'$e'.contains(c.privateKey!))));
  });
}
