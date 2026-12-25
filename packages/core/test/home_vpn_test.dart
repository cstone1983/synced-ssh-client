import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:sshsync_core/sshsync_core.dart';
import 'package:test/test.dart';

String key(String letter) => base64.encode(utf8.encode(letter * 32));

/// A tunnel that leads to a port on this computer.
class FakeTunnel implements Tunnel {
  final FakeEngine engine;
  final String startedWith;
  bool shared;
  String endpoint;
  bool stopped = false;
  TunnelStatus now = const TunnelStatus(handshake: Duration.zero, open: 1);
  FakeTunnel(this.engine, this.startedWith, this.shared) : endpoint = startedWith;

  @override
  Future<Socket> dial(String host, int port) async {
    engine.dialed.add('$host:$port');
    final why = engine.fails;
    if (why != null) throw TunnelDialException(why);
    return Socket.connect('127.0.0.1', engine.leadsTo);
  }

  @override
  TunnelStatus get status => now;
  @override
  void setEndpoint(String e) => endpoint = e;
  @override
  void setShared(bool s, int keepalive) => shared = s;
  @override
  void stop() => stopped = true;
}

class FakeEngine implements TunnelEngine {
  int leadsTo = 0;
  String? fails;
  final dialed = <String>[];
  final started = <FakeTunnel>[];
  @override
  Future<Tunnel> start(VpnConfig c, String endpoint, {required bool shared}) async {
    final t = FakeTunnel(this, endpoint, shared);
    started.add(t);
    return t;
  }

  @override
  ({String privateKey, String publicKey}) keys([String? p]) => (privateKey: p ?? key('p'), publicKey: key('u'));
}

void main() {
  late SodiumCrypto crypto;
  late Store store;
  late FakeEngine engine;
  late HomeVpn vpn;
  late ServerSocket far;

  /// Where direct connections went, and whether they work.
  final direct = <String>[];
  var directWorks = true, away = true, busy = false;
  final names = <String, String>{};

  setUpAll(() async => crypto = await SodiumCrypto.load());
  setUp(() async {
    final v = Vault(crypto);
    await v.create('p', params: KdfParams.fast);
    store = Store.memory(v);
    engine = FakeEngine();
    far = await ServerSocket.bind('127.0.0.1', 0);
    far.listen((s) => s.drain<void>().ignore());
    engine.leadsTo = far.port;
    direct.clear();
    directWorks = away = true;
    busy = false;
    names
      ..clear()
      ..['home.example.com'] = '203.0.113.9'
      ..['nas.example.com'] = '198.51.100.5'
      ..['web.example.com'] = '203.0.113.80';
    vpn = HomeVpn(store, engine,
        deviceName: () => 'phone',
        inUse: () => busy,
        ownAddresses: () async => [InternetAddress(away ? '10.9.9.9' : '198.51.100.77')],
        lookup: (h) async =>
            names[h] == null ? throw const SocketException('unknown') : [InternetAddress(names[h]!)],
        connect: (h, p, t) async {
          direct.add('$h:$p');
          if (!directWorks) throw const SocketException('unreachable');
          return Socket.connect('127.0.0.1', far.port);
        },
        checkEvery: const Duration(milliseconds: 20),
        idleAfter: const Duration(milliseconds: 100),
        silentAfter: const Duration(milliseconds: 50));
  });
  tearDown(() async {
    vpn.dispose();
    await far.close();
  });

  String save({String name = 'Home', String endpoint = 'home.example.com:51820'}) => store.saveVpn(VpnConfig(
      name: name,
      endpoint: endpoint,
      serverKey: key('s'),
      publicKey: key('u'),
      privateKey: key('p'),
      addresses: const ['192.0.2.2/32'],
      dns: const ['198.51.100.1'],
      domains: const ['lan.test'],
      networks: const ['198.51.100.0/24']));

  void usedBy(String id, String device, String name, int at) =>
      store.update(id, {VpnConfig.usedField(device): {'name': name, 'at': at}});

  Future<bool> goesHome(String host, {VpnUse use = VpnUse.auto}) async {
    final d = await vpn.dial(host, 22, use: use);
    d.socket.destroy();
    return d.viaVpn;
  }

  Future<void> until(bool Function() ok) async {
    for (var i = 0; !ok(); i++) {
      if (i > 200) fail('never happened');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  test('off, or not set up: everything goes directly', () async {
    expect(await goesHome('198.51.100.5'), isFalse);
    save();
    expect(await goesHome('198.51.100.5'), isFalse);
    expect(engine.started, isEmpty);
    await expectLater(vpn.dial('198.51.100.5', 22, use: VpnUse.always),
        throwsA(isA<VpnFailure>().having((e) => e.trouble, 'trouble', VpnTrouble.off)));
  });

  test('away: hosts at home go through it, the rest does not', () async {
    save();
    expect(vpn.turnOn(), isNull);
    expect(engine.started, isEmpty, reason: 'nothing needs it yet');
    expect(await goesHome('198.51.100.5'), isTrue);
    expect(await goesHome('nas.example.com'), isTrue, reason: 'its address is at home');
    expect(await goesHome('nas.lan.test'), isTrue, reason: 'its domain is at home');
    expect(await goesHome('only-home-dns-knows'), isTrue);
    expect(direct, isEmpty);
    expect(await goesHome('203.0.113.1'), isFalse);
    expect(await goesHome('web.example.com'), isFalse);
    expect(await goesHome('198.51.100.5', use: VpnUse.never), isFalse);
    expect(await goesHome('203.0.113.1', use: VpnUse.always), isTrue);
    expect(engine.started, hasLength(1));
    expect(engine.started.single.startedWith, '203.0.113.9:51820', reason: 'the name was looked up');
    expect(vpn.connected, isTrue);
  });

  test('at home it stays down', () async {
    save();
    vpn.turnOn();
    away = false;
    final d = await vpn.dial('198.51.100.5', 22);
    d.socket.destroy();
    expect((d.viaVpn, d.unsure), (false, true));
    expect(engine.started, isEmpty);
  });

  test('a network with the same addresses: tries directly, then the VPN', () async {
    save();
    vpn.turnOn();
    away = false;
    directWorks = false;
    expect(await goesHome('198.51.100.5'), isTrue);
    expect(direct, hasLength(1));
    // The machine that answered was another one.
    directWorks = true;
    final d = await vpn.dial('198.51.100.5', 22, avoidDirect: true);
    d.socket.destroy();
    expect(d.viaVpn, isTrue);
    expect(direct, hasLength(1));
  });

  test('at home with the machine off, the VPN is not what gets blamed', () async {
    save();
    vpn.turnOn();
    away = false;
    directWorks = false;
    engine.fails = 'no_answer';
    await expectLater(vpn.dial('198.51.100.5', 22), throwsA(isA<SocketException>()));
    expect(vpn.failed, isNull);
  });

  test('goes down when nothing uses it, and up again', () async {
    save();
    vpn.turnOn();
    await goesHome('198.51.100.5');
    final t = engine.started.single;
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(t.stopped, isFalse, reason: 'a connection is open');
    t.now = const TunnelStatus(handshake: Duration.zero, idle: Duration(seconds: 1));
    await until(() => t.stopped);
    expect(vpn.up, isFalse);
    expect(vpn.paused, isNull);
    expect(await goesHome('198.51.100.5'), isTrue);
    expect(engine.started, hasLength(2));
  });

  test('connections at the same moment share one tunnel', () async {
    save();
    vpn.turnOn();
    await Future.wait([for (var i = 0; i < 5; i++) goesHome('198.51.100.$i')]);
    expect(engine.started, hasLength(1));
  });

  test('another device takes over: says so and does not come back by itself', () async {
    final id = save();
    vpn.turnOn();
    await goesHome('198.51.100.5');
    final t = engine.started.single;
    expect(t.shared, isFalse);
    usedBy(id, 'pc000000', 'PC', 5);
    await until(() => t.shared);
    t.now = const TunnelStatus(handshake: Duration.zero, taken: true);
    await until(() => t.stopped);
    expect(vpn.paused, contains('Another device'));
    for (var i = 0; i < 3; i++) {
      await expectLater(vpn.dial('198.51.100.5', 22),
          throwsA(isA<VpnFailure>().having((e) => e.trouble, 'trouble', VpnTrouble.paused)));
    }
    expect(engine.started, hasLength(1), reason: 'no attempt of its own');
    // The user opens a host, or turns it on again.
    vpn.userAsked();
    expect(await goesHome('198.51.100.5'), isTrue);
    expect(engine.started.last.shared, isTrue);
  });

  test('the vault says that another device took over', () async {
    final id = save();
    usedBy(id, 'pc000000', 'PC', 5);
    vpn.turnOn(id);
    await goesHome('198.51.100.5');
    final t = engine.started.single;
    // Older news that only arrives now is not a takeover.
    usedBy(id, 'pc000000', 'PC', 6);
    await pumpEventQueue();
    expect(t.stopped, isFalse);
    usedBy(id, 'pc000000', 'PC', DateTime.now().millisecondsSinceEpoch + 1000);
    await until(() => t.stopped);
    expect(vpn.paused, contains('in use on PC'));
  });

  test('a clock that runs ahead is no takeover', () async {
    final id = save();
    usedBy(id, 'pc000000', 'PC', DateTime.now().millisecondsSinceEpoch + 60000);
    vpn.turnOn(id);
    await goesHome('198.51.100.5');
    store.put(RecordType.host, {'nickname': 'x'});
    await pumpEventQueue();
    expect(engine.started.single.stopped, isFalse);
  });

  test('each device picks a setup of its own where there is one', () async {
    final pc = save(name: 'A, PC'), phone = save(name: 'B, phone');
    usedBy(pc, 'pc000000', 'PC', 5);
    expect(vpn.chosen!.id, phone);
    vpn.turnOn();
    expect(store.vpn(phone)!.users.single.name, 'phone');
    expect(store.vpn(pc)!.users.single.name, 'PC');
    // Marked once: using it alone writes nothing more to the vault.
    final pending = store.syncRow(phone)!.state.clocks;
    await goesHome('198.51.100.5');
    expect(store.syncRow(phone)!.state.clocks, pending);
  });

  test('two setups that others use: the user has to pick', () {
    for (final n in ['A', 'B']) {
      usedBy(save(name: n), 'pc00000$n', n, 5);
    }
    expect(vpn.chosen, isNull);
    expect(vpn.turnOn(), isNotNull);
    expect(vpn.on, isFalse);
  });

  test('an unfinished setup says what is missing', () {
    store.saveVpn(VpnConfig(name: 'x', publicKey: key('u'), privateKey: key('p')));
    final id = store.vpns.single.id;
    expect(vpn.turnOn(id), "the router's public key");
    expect(vpn.on, isFalse);
  });

  test('syncing by itself never takes a shared setup from another device', () async {
    final id = save();
    usedBy(id, 'pc000000', 'PC', 5);
    vpn.turnOn(id);
    await expectLater(vpn.dialQuietly('198.51.100.5', 443), throwsA(isA<VpnFailure>()));
    expect(engine.started, isEmpty);
    (await vpn.dialQuietly('203.0.113.1', 443)).destroy();
    // Up for a session: then it rides along.
    await goesHome('198.51.100.5');
    (await vpn.dialQuietly('198.51.100.5', 443)).destroy();
    expect(engine.dialed.last, '198.51.100.5:443');
  });

  test('its own setup is used for syncing too', () async {
    save();
    vpn.turnOn();
    (await vpn.dialQuietly('198.51.100.5', 443)).destroy();
    expect(engine.dialed, ['198.51.100.5:443']);
  });

  test('home got a new address', () async {
    save();
    vpn.turnOn();
    await goesHome('198.51.100.5');
    final t = engine.started.single;
    names['home.example.com'] = '203.0.113.10';
    t.now = const TunnelStatus(handshake: Duration(minutes: 1), silent: Duration(seconds: 1), open: 1);
    await until(() => t.endpoint == '203.0.113.10:51820');
    expect(t.stopped, isFalse, reason: 'the open session carries on');
  });

  test('no answer: starts afresh the next time', () async {
    save();
    vpn.turnOn();
    engine.fails = 'no_answer';
    final wait = vpn.dial('198.51.100.5', 22);
    await expectLater(wait, throwsA(isA<VpnFailure>().having((e) => e.trouble, 'trouble', VpnTrouble.noAnswer)));
    engine.started.single.now = const TunnelStatus();
    await expectLater(vpn.dial('198.51.100.5', 22), throwsA(isA<VpnFailure>()));
    expect(vpn.failed, contains('does not answer'));
    expect(vpn.on, isTrue);
    engine.fails = null;
    expect(await goesHome('198.51.100.5'), isTrue);
    expect(vpn.failed, isNull);
    expect(engine.started.length, greaterThan(1));
  });

  test('a failure is no longer shown once at home, or after turning it off', () async {
    save();
    vpn.turnOn();
    engine.fails = 'no_answer';
    Future<void> fail() async {
      away = true;
      await expectLater(vpn.dial('198.51.100.5', 22), throwsA(isA<VpnFailure>()));
      expect(vpn.failed, isNotNull);
    }

    await fail();
    away = false;
    expect(await goesHome('198.51.100.5'), isFalse);
    expect(vpn.failed, isNull);
    await fail();
    vpn.turnOff();
    expect(vpn.failed, isNull);
    vpn.turnOn();
    expect(vpn.failed, isNull);
  });

  test('offline: the name of home cannot be found', () async {
    save();
    vpn.turnOn();
    names.clear();
    await expectLater(vpn.dial('198.51.100.5', 22),
        throwsA(isA<VpnFailure>().having((e) => e.message, 'text', contains('home.example.com'))));
  });

  test('locked: only sessions that are open keep it', () async {
    save();
    vpn.turnOn();
    busy = true;
    await goesHome('198.51.100.5');
    vpn.beforeLock();
    store.vault.lock();
    vpn.letGo();
    expect(engine.started.single.stopped, isFalse);
    // The session drops and reconnects while locked, on a new tunnel.
    engine.started.single.now = const TunnelStatus(idle: Duration(seconds: 1));
    await until(() => !vpn.up);
    expect(await goesHome('198.51.100.5'), isTrue);
    expect(engine.started, hasLength(2));
    busy = false;
    vpn.letGo();
    expect(engine.started.last.stopped, isTrue);
    expect(await goesHome('198.51.100.5'), isFalse, reason: 'nothing to connect with until it is unlocked');
  });

  test('locked with no session: it goes down at once', () async {
    save();
    vpn.turnOn();
    await goesHome('198.51.100.5');
    vpn.beforeLock();
    store.vault.lock();
    vpn.letGo();
    expect(engine.started.single.stopped, isTrue);
  });

  test('turning it off or deleting the setup stops it', () async {
    final id = save();
    vpn.turnOn();
    await goesHome('198.51.100.5');
    vpn.turnOff();
    expect(engine.started.single.stopped, isTrue);
    expect(await goesHome('198.51.100.5'), isFalse);
    vpn.turnOn();
    await goesHome('198.51.100.5');
    store.delete(id);
    await until(() => engine.started.last.stopped);
    expect(vpn.paused, contains('deleted'));
    expect(vpn.turnOn(), isNotNull);
  });

  test('an edited setup is used from the next connection on', () async {
    final id = save();
    vpn.turnOn();
    await goesHome('198.51.100.5');
    store.saveVpn(store.vpn(id)!.copyWith(endpoint: '203.0.113.20:1'));
    await pumpEventQueue();
    expect(engine.started.single.stopped, isFalse);
    engine.started.single.now = const TunnelStatus();
    store.saveVpn(store.vpn(id)!.copyWith(name: 'New name'));
    await until(() => engine.started.first.stopped);
    await goesHome('198.51.100.5');
    expect(engine.started.last.startedWith, '203.0.113.20:1');
  });

  group('SSH', () {
    late SessionManager mgr;
    setUp(() => mgr = SessionManager(store, NoPrompts(), limits: const ConnectLimits(handshake: Duration(milliseconds: 300)))..dial = vpn.dial);
    tearDown(() => mgr.closeAll());

    test('a paused VPN is no reason to keep trying', () async {
      save();
      vpn.turnOn();
      engine.fails = 'taken';
      await expectLater(vpn.dial('198.51.100.5', 22), throwsA(isA<VpnFailure>()));
      engine.started.last.now = const TunnelStatus(taken: true);
      await until(() => vpn.paused != null);
      final s = mgr.open(const ConnectSpec(label: 'nas', host: '198.51.100.5', username: 'u', password: 'p'), autoReconnect: true);
      await until(() => s.state == SessionState.disconnected);
      expect(s.error, vpn.paused);
      expect(s.reconnectIn, isNull);
    });

    test('no answer from home is worth another try', () async {
      save();
      vpn.turnOn();
      engine.fails = 'no_answer';
      final s = mgr.open(const ConnectSpec(label: 'nas', host: '198.51.100.5', username: 'u', password: 'p'), autoReconnect: true);
      await until(() => s.state == SessionState.disconnected);
      expect(s.error, contains('home VPN does not answer'));
      expect(s.reconnectIn, isNotNull);
    });

    test("a host's own setting is followed", () async {
      save();
      vpn.turnOn();
      final id = store.put(RecordType.host, {'nickname': 'x', 'hostname': '203.0.113.1', 'vpn': 'always'});
      expect(ConnectSpec.fromHost(store, store.get(id)!).vpn, VpnUse.always);
      store.update(id, {'vpn': null});
      expect(ConnectSpec.fromHost(store, store.get(id)!).vpn, VpnUse.auto);
    });
  });
}

class NoPrompts implements SshPrompts {
  @override
  Future<bool> confirmHostKey(HostKeyQuestion q) async => false;
  @override
  Future<String?> password(String label, {required bool retry}) async => null;
  @override
  Future<List<String>?> keyboardInteractive(String label, String instruction, List<InteractivePrompt> prompts) async => null;
}
