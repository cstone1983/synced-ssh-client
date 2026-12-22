import 'dart:async';
import 'dart:io';

import 'package:sshsync_core/sshsync_core.dart';
import 'package:test/test.dart';

/// Connecting, against servers that never get as far as SSH. No sshd needed.
class NoPrompts implements SshPrompts {
  @override
  Future<bool> confirmHostKey(HostKeyQuestion q) async => false;
  @override
  Future<String?> password(String label, {required bool retry}) async => null;
  @override
  Future<List<String>?> keyboardInteractive(String label, String instruction,
          List<InteractivePrompt> prompts) async =>
      null;
}

void main() {
  late Store store;
  late SessionManager mgr;

  setUp(() async {
    final v = Vault(await SodiumCrypto.load());
    await v.create('p', params: KdfParams.fast);
    store = Store.memory(v);
    mgr = SessionManager(store, NoPrompts(),
        limits: const ConnectLimits(handshake: Duration(milliseconds: 400)));
  });
  tearDown(() => mgr.closeAll());

  /// Accepts connections and says nothing. [open] has the live ones.
  Future<({int port, List<Socket> all, Set<Socket> open})> silentServer() async {
    final server = await ServerSocket.bind('127.0.0.1', 0);
    final all = <Socket>[], open = <Socket>{};
    server.listen((s) {
      all.add(s);
      open.add(s);
      s.listen((_) {}, onDone: () {
        open.remove(s);
        s.destroy();
      }, onError: (_) => open.remove(s));
    });
    addTearDown(server.close);
    return (port: server.port, all: all, open: open);
  }

  Future<void> until(bool Function() ok, String what) async {
    for (var i = 0; i < 100; i++) {
      if (ok()) return;
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
    fail('never happened: $what');
  }

  ConnectSpec spec(int port) => ConnectSpec(
      label: 'quiet', host: '127.0.0.1', port: port, username: 'u', password: 'p');

  test('a server that accepts and says nothing is given up on', () async {
    final srv = await silentServer();
    final s = mgr.open(spec(srv.port), autoReconnect: true);
    await until(() => s.state == SessionState.disconnected, 'gave up');
    expect(s.error, contains('stopped answering'));
    expect(s.reconnectIn, isNotNull, reason: 'worth another try');
    await until(() => srv.open.isEmpty, 'socket closed');
  });

  test('closing the tab while it connects closes the connection', () async {
    mgr = SessionManager(store, NoPrompts());
    final srv = await silentServer();
    final s = mgr.open(spec(srv.port));
    await until(() => srv.open.length == 1, 'connected');
    mgr.close(s);
    expect(s.state, SessionState.disconnected);
    await until(() => srv.open.isEmpty, 'socket closed');
  });

  test('reconnecting while the first attempt still runs leaves one connection', () async {
    mgr = SessionManager(store, NoPrompts());
    final srv = await silentServer();
    final s = mgr.open(spec(srv.port));
    await until(() => srv.all.length == 1, 'first attempt');
    s.disconnect();
    unawaited(s.connect());
    await until(() => srv.all.length == 2, 'second attempt');
    await until(() => srv.open.length == 1, 'first one closed');
    expect(s.state, SessionState.connecting, reason: 'the old attempt must not end the new one');
  });

  group('jump hosts', () {
    Rec host(String name, {String? jump}) => store.get(store.put('host',
        {'nickname': name, 'hostname': '127.0.0.1', 'port': 1, 'jump_host_id': jump}))!;

    Future<SshFailure> failure(Rec h) async {
      try {
        (await sshConnect(ConnectSpec.fromHost(store, h), mgr.knownHosts, mgr.prompts)).close();
      } on SshFailure catch (e) {
        return e;
      }
      fail('connected');
    }

    test('a deleted one stops the connection instead of going direct', () async {
      final bastion = host('bastion'), web = host('web', jump: bastion.id);
      store.delete(bastion.id);
      final e = await failure(web);
      expect(e.message, contains('jump host for web no longer exists'));
    });

    test('a circle is reported', () async {
      final a = host('a'), b = host('b', jump: a.id);
      store.update(a.id, {'jump_host_id': b.id});
      expect((await failure(store.get(a.id)!)).message, contains('lead back'));
    });
  });
}
