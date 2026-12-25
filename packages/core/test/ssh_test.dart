@Tags(['ssh'])
library;

// Real connections against a local OpenSSH server. Needs root and sshd;
// skipped otherwise.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:sshsync_core/sshsync_core.dart';
import 'package:test/test.dart';

const user = 'sshsynctest';
const pass = 'Pw-12345-test';

class Prompts implements SshPrompts {
  bool acceptHostKey = true;
  String? passwordAnswer;
  final hostKeyQuestions = <HostKeyQuestion>[];
  final passwordCalls = <bool>[];
  final labels = <String>[];

  @override
  Future<bool> confirmHostKey(HostKeyQuestion q) async {
    hostKeyQuestions.add(q);
    return acceptHostKey;
  }

  @override
  Future<String?> password(String label, {required bool retry}) async {
    passwordCalls.add(retry);
    labels.add(label);
    final p = passwordAnswer;
    passwordAnswer = null;
    return p;
  }

  /// Answers for questions that are not a plain password, in order.
  final otherAnswers = <String>[];
  final otherQuestions = <String>[];

  @override
  Future<List<String>?> keyboardInteractive(String label, String instruction,
      List<InteractivePrompt> prompts) async {
    otherQuestions.addAll(prompts.map((p) => p.text.trim()));
    if (otherAnswers.isEmpty) return null;
    return [for (final _ in prompts) otherAnswers.removeAt(0)];
  }
}

const codeModule =
    '/usr/lib/x86_64-linux-gnu/security/pam_google_authenticator.so';

bool get canRun =>
    Platform.isLinux &&
    File('/usr/sbin/sshd').existsSync() &&
    Process.runSync('id', ['-u']).stdout.toString().trim() == '0';

void main() {
  if (!canRun) {
    test('ssh tests', () {}, skip: 'needs root and /usr/sbin/sshd');
    return;
  }

  late SodiumCrypto c;
  late Directory tmp;
  late Store store;
  late Prompts prompts;
  late SessionManager mgr;
  Process? sshd;
  const port = 22922;

  /// Host key file for [type]; the ed25519 one keeps its old name.
  String keyFile(String type) =>
      type == 'ed25519' ? '${tmp.path}/hostkey' : '${tmp.path}/hostkey_$type';

  String fingerprintOf(String type) => Process.runSync(
          'ssh-keygen', ['-lf', '${keyFile(type)}.pub'])
      .stdout
      .toString()
      .split(' ')[1];

  /// Restarts sshd with one host key per entry of [types] (ssh-keygen -t
  /// names). [hostKeyAlgorithms] limits what the server offers.
  Future<void> startSshd(
      {bool newHostKey = false,
      List<String> types = const ['ed25519'],
      String? hostKeyAlgorithms,
      String? kexAlgorithms}) async {
    sshd?.kill();
    await sshd?.exitCode;
    for (final type in types) {
      final key = keyFile(type);
      if (newHostKey || !File(key).existsSync()) {
        for (final f in [key, '$key.pub']) {
          if (File(f).existsSync()) File(f).deleteSync();
        }
        Process.runSync('ssh-keygen', ['-q', '-t', type, '-N', '', '-f', key]);
      }
    }
    File('${tmp.path}/sshd_config').writeAsStringSync('''
Port $port
ListenAddress 127.0.0.1
${types.map((t) => 'HostKey ${keyFile(t)}').join('\n')}
${hostKeyAlgorithms == null ? '' : 'HostKeyAlgorithms $hostKeyAlgorithms'}
${kexAlgorithms == null ? '' : 'KexAlgorithms $kexAlgorithms'}
PidFile ${tmp.path}/sshd.pid
PasswordAuthentication yes
KbdInteractiveAuthentication no
PubkeyAuthentication yes
UsePAM yes
AllowUsers $user
AllowTcpForwarding yes
''');
    Directory('/run/sshd').createSync(recursive: true);
    sshd = await Process.start(
        '/usr/sbin/sshd', ['-D', '-e', '-f', '${tmp.path}/sshd_config']);
    sshd!.stderr.drain<void>();
    sshd!.stdout.drain<void>();
    for (var i = 0; i < 50; i++) {
      try {
        (await Socket.connect('127.0.0.1', port)).destroy();
        return;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    fail('sshd did not start');
  }

  setUpAll(() async {
    c = await SodiumCrypto.load();
    tmp = Directory.systemTemp.createTempSync('sshsync-ssh');
    Process.runSync('userdel', ['-r', user]);
    final add = Process.runSync('useradd', ['-m', '-s', '/bin/bash', user]);
    expect(add.exitCode, 0, reason: '${add.stderr}');
    final p = await Process.start('chpasswd', []);
    p.stdin.writeln('$user:$pass');
    await p.stdin.close();
    expect(await p.exitCode, 0);
    await startSshd();
  });

  tearDownAll(() async {
    sshd?.kill();
    Process.runSync('userdel', ['-r', user]);
    tmp.deleteSync(recursive: true);
  });

  setUp(() async {
    final v = Vault(c);
    await v.create('p', params: KdfParams.fast);
    store = Store.memory(v);
    prompts = Prompts();
    mgr = SessionManager(store, prompts);
  });

  tearDown(() => mgr.closeAll());

  ConnectSpec spec(
          {String? password = pass,
          String? key,
          String order = AuthOrder.keyThenPassword,
          int p = port,
          bool legacy = false,
          ConnectSpec? jump}) =>
      ConnectSpec(
          label: 'test',
          host: '127.0.0.1',
          port: p,
          username: user,
          password: password,
          privateKeyPem: key,
          authOrder: order,
          legacyAlgorithms: legacy,
          jump: jump);

  Future<String> runShell(TerminalSession s, String marker, String cmd) async {
    final out = StringBuffer();
    s.onData = out.write;
    for (var i = 0; i < 100 && s.state == SessionState.connecting; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(s.state, SessionState.connected, reason: s.error);
    s.write('$cmd\n');
    for (var i = 0; i < 100 && !out.toString().contains(marker); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return out.toString();
  }

  test('password login, shell I/O, resize, host state recorded', () async {
    final host = store.put('host', {'nickname': 'local', 'hostname': '127.0.0.1', 'port': port,
      'credential_id': store.put('credential', {'label': 'c', 'username': user, 'password': pass}),
      'startup_command': 'echo started-\$((40+2))'});
    final s = mgr.openHost(store.get(host)!);
    s.resize(100, 30);
    final out = await runShell(s, 'cols=100', 'echo cols=\$(tput cols 2>/dev/null || stty size | cut -d" " -f2)');
    expect(out, contains('started-42'));
    expect(out, contains('cols=100'));
    expect(mgr.hostState(host)['status'], 'connected');
    expect(mgr.hostState(host)['last_connected_at'], isA<int>());
    expect(mgr.activeCount, 1);
    s.disconnect();
    expect(s.state, SessionState.disconnected);
    expect(mgr.activeCount, 0);
  });

  test('trust on first use, remembered, and a changed key is blocked', () async {
    final conn = await sshConnect(spec(), mgr.knownHosts, prompts);
    conn.close();
    expect(prompts.hostKeyQuestions, hasLength(1));
    expect(prompts.hostKeyQuestions.single.changed, isFalse);
    expect(prompts.hostKeyQuestions.single.keyType, 'ssh-ed25519');
    final fp = prompts.hostKeyQuestions.single.fingerprint;
    final real = Process.runSync('ssh-keygen', ['-lf', '${tmp.path}/hostkey.pub']).stdout.toString().split(' ')[1];
    expect(fp, real, reason: 'same fingerprint ssh-keygen shows');
    expect(store.list('known_host').single.str('fingerprint'), fp);

    (await sshConnect(spec(), mgr.knownHosts, prompts)).close();
    expect(prompts.hostKeyQuestions, hasLength(1), reason: 'not asked again');

    await startSshd(newHostKey: true);
    prompts.acceptHostKey = false;
    await expectLater(sshConnect(spec(), mgr.knownHosts, prompts),
        throwsA(isA<SshFailure>().having((e) => e.kind, 'kind', SshFailureKind.hostKey)));
    expect(prompts.hostKeyQuestions.last.changed, isTrue);
    expect(prompts.hostKeyQuestions.last.previousFingerprint, fp);
    expect(store.list('known_host').single.str('fingerprint'), fp, reason: 'old key kept');

    prompts.acceptHostKey = true;
    (await sshConnect(spec(), mgr.knownHosts, prompts)).close();
    expect(store.list('known_host').single.str('fingerprint'), isNot(fp));
  });

  test('a key of another type is a changed key, not a first connection', () async {
    addTearDown(startSshd);
    await startSshd(types: ['ed25519']);
    (await sshConnect(spec(), mgr.knownHosts, prompts)).close();
    final edFp = fingerprintOf('ed25519');
    expect(prompts.hostKeyQuestions.single.changed, isFalse);

    // Same host and port, but now the server only has an ECDSA key.
    await startSshd(types: ['ecdsa'], newHostKey: true);
    prompts.acceptHostKey = false;
    await expectLater(sshConnect(spec(), mgr.knownHosts, prompts),
        throwsA(isA<SshFailure>()
            .having((e) => e.kind, 'kind', SshFailureKind.hostKey)
            .having((e) => e.message, 'message', contains('changed'))));
    final q = prompts.hostKeyQuestions.last;
    expect(q.changed, isTrue, reason: 'a swapped key type must warn');
    expect(q.keyType, startsWith('ecdsa-sha2-'));
    expect(q.fingerprint, fingerprintOf('ecdsa'));
    expect(q.previousFingerprint, edFp);
    expect(q.previousKeyType, 'ssh-ed25519');
    expect(store.list('known_host').single.str('fingerprint'), edFp, reason: 'old key kept when declined');

    prompts.acceptHostKey = true;
    (await sshConnect(spec(), mgr.knownHosts, prompts)).close();
    final rows = store.list('known_host');
    expect(rows, hasLength(1), reason: 'accepting replaces the old key');
    expect(rows.single.str('fingerprint'), fingerprintOf('ecdsa'));

    final asked = prompts.hostKeyQuestions.length;
    (await sshConnect(spec(), mgr.knownHosts, prompts)).close();
    expect(prompts.hostKeyQuestions, hasLength(asked), reason: 'new key remembered');
  });

  test('one RSA key: rsa-sha2-512, rsa-sha2-256 and ssh-rsa share one entry', () async {
    addTearDown(startSshd);
    await startSshd(types: ['rsa'], newHostKey: true);
    (await sshConnect(spec(), mgr.knownHosts, prompts)).close();
    expect(prompts.hostKeyQuestions.single.keyType, 'rsa-sha2-512');
    expect(prompts.hostKeyQuestions.single.fingerprint, fingerprintOf('rsa'));

    await startSshd(types: ['rsa'], hostKeyAlgorithms: 'rsa-sha2-256');
    (await sshConnect(spec(), mgr.knownHosts, prompts)).close();
    await startSshd(types: ['rsa'], hostKeyAlgorithms: 'ssh-rsa');
    (await sshConnect(spec(legacy: true), mgr.knownHosts, prompts)).close();

    expect(prompts.hostKeyQuestions, hasLength(1), reason: 'same key under every RSA signature name');
    expect(store.list('known_host'), hasLength(1), reason: 'no duplicate entries');
  });

  test('legacy mode still speaks group14-sha1 but never group1-sha1', () async {
    addTearDown(startSshd);
    await startSshd(kexAlgorithms: 'diffie-hellman-group14-sha1');
    (await sshConnect(spec(legacy: true), mgr.knownHosts, prompts)).close();
    await expectLater(sshConnect(spec(), mgr.knownHosts, prompts), throwsA(isA<SshFailure>()),
        reason: 'sha1 key exchange only in legacy mode');

    await startSshd(kexAlgorithms: 'diffie-hellman-group1-sha1');
    await expectLater(
        sshConnect(spec(legacy: true), mgr.knownHosts, prompts), throwsA(isA<SshFailure>()));
  });

  test('a server that adds a key type keeps presenting the trusted one', () async {
    addTearDown(startSshd);
    await startSshd(types: ['ecdsa'], newHostKey: true);
    (await sshConnect(spec(), mgr.knownHosts, prompts)).close();
    expect(prompts.hostKeyQuestions.single.keyType, startsWith('ecdsa-sha2-'));

    // ed25519 is preferred by default; the trusted ECDSA key must win here.
    await startSshd(types: ['ed25519', 'ecdsa'], newHostKey: false);
    (await sshConnect(spec(), mgr.knownHosts, prompts)).close();
    expect(prompts.hostKeyQuestions, hasLength(1), reason: 'no false "changed" alarm');

    // A host we never trusted still gets the default order.
    final fresh = KnownHosts(store);
    store.list('known_host').forEach((r) => store.delete(r.id));
    (await sshConnect(spec(), fresh, prompts)).close();
    expect(prompts.hostKeyQuestions.last.keyType, 'ssh-ed25519');
    expect(prompts.hostKeyQuestions.last.changed, isFalse);
  });

  test('install key, key only, key then password fallback, password only', () async {
    final key = Keys.generateEd25519(c, comment: 'sshsync-test');
    final conn = await sshConnect(spec(), mgr.knownHosts, prompts);
    await installPublicKey(conn.client, key.publicLine);
    await installPublicKey(conn.client, key.publicLine);
    conn.close();
    final auth = File('/home/$user/.ssh/authorized_keys');
    expect(auth.readAsLinesSync().where((l) => l == key.publicLine), hasLength(1), reason: 'not duplicated');
    expect(Process.runSync('stat', ['-c', '%a', auth.path]).stdout.toString().trim(), '600');
    expect(Process.runSync('stat', ['-c', '%a', '/home/$user/.ssh']).stdout.toString().trim(), '700');

    (await sshConnect(spec(password: null, key: key.privatePem, order: AuthOrder.keyOnly), mgr.knownHosts, prompts)).close();
    expect(prompts.passwordCalls, isEmpty);

    final other = Keys.generateEd25519(c);
    (await sshConnect(spec(key: other.privatePem), mgr.knownHosts, prompts)).close();

    await expectLater(sshConnect(spec(key: other.privatePem, order: AuthOrder.keyOnly), mgr.knownHosts, prompts),
        throwsA(isA<SshFailure>().having((e) => e.kind, 'kind', SshFailureKind.auth)));

    (await sshConnect(spec(key: other.privatePem, order: AuthOrder.passwordOnly), mgr.knownHosts, prompts)).close();

    await expectLater(sshConnect(spec(password: null, order: AuthOrder.keyOnly), mgr.knownHosts, prompts),
        throwsA(isA<SshFailure>().having((e) => e.message, 'message', contains('key only'))));

    await expectLater(installPublicKey(conn.client, "x'; rm -rf ~; '"), throwsA(isA<SshFailure>()));
  });

  test('prompted password: asked, retried on a wrong one, cancel aborts', () async {
    prompts.passwordAnswer = pass;
    (await sshConnect(spec(password: null), mgr.knownHosts, prompts)).close();
    expect(prompts.passwordCalls, [false]);

    prompts.passwordCalls.clear();
    await expectLater(sshConnect(spec(password: 'wrong'), mgr.knownHosts, prompts),
        throwsA(isA<SshFailure>().having((e) => e.kind, 'kind', SshFailureKind.cancelled)));
    expect(prompts.passwordCalls, [true], reason: 'asked again after the stored one failed');

    prompts.passwordCalls.clear();
    prompts.passwordAnswer = pass;
    (await sshConnect(spec(password: 'wrong'), mgr.knownHosts, prompts)).close();
    expect(prompts.passwordCalls, [true], reason: 'a corrected password connects');
  });

  test('unreachable host reports clearly and does not retry auth failures', () async {
    await expectLater(sshConnect(spec(p: 22923), mgr.knownHosts, prompts),
        throwsA(isA<SshFailure>().having((e) => e.kind, 'kind', SshFailureKind.unreachable)));
    final s = mgr.open(spec(p: 22923), autoReconnect: true);
    for (var i = 0; i < 50 && s.state == SessionState.connecting; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(s.state, SessionState.disconnected);
    expect(s.reconnectIn, 2, reason: 'unreachable is retried');
    expect(mgr.activeCount, greaterThanOrEqualTo(1),
        reason: 'a session waiting to retry keeps the background service up');
    s.cancelReconnect();
    expect(s.reconnectIn, isNull);
    mgr.close(s);
  });

  test('typing exit ends the session without reconnecting', () async {
    final s = mgr.open(spec(), autoReconnect: true);
    for (var i = 0; i < 100 && s.state != SessionState.connected; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(s.state, SessionState.connected, reason: s.error);
    s.write('exit\n');
    for (var i = 0; i < 100 && s.state != SessionState.disconnected; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(s.state, SessionState.disconnected);
    expect(s.reconnectIn, isNull, reason: 'a clean exit is not a dropped connection');
    expect(s.error, 'Session ended.');
    mgr.close(s);
  });

  group('a one-time code', () {
    const codePort = 22924;
    Process? codeSshd;
    late File codes;

    // An sshd with its own PAM service, so the machine's own sign-in rules
    // are left alone. OpenSSH before 9.8 names the service after the program;
    // later ones have a setting for it, which the older ones refuse.
    Future<void> start(String methods, List<String> pam) async {
      codeSshd?.kill();
      await codeSshd?.exitCode;
      const name = 'sshsync-code-sshd';
      final bin = '${tmp.path}/$name';
      if (!File(bin).existsSync()) File('/usr/sbin/sshd').copySync(bin);
      File('/etc/pam.d/$name').writeAsStringSync('${pam.join('\n')}\naccount required pam_permit.so\nsession required pam_permit.so\n');
      final config = File('${tmp.path}/code_config');
      final settings = '''
Port $codePort
ListenAddress 127.0.0.1
HostKey ${tmp.path}/hostkey
PidFile none
PasswordAuthentication no
KbdInteractiveAuthentication yes
PubkeyAuthentication yes
AuthenticationMethods $methods
UsePAM yes
AllowUsers $user
''';
      config.writeAsStringSync('${settings}PAMServiceName $name\n');
      if (Process.runSync(bin, ['-t', '-f', config.path]).exitCode != 0) {
        config.writeAsStringSync(settings);
      }
      codeSshd = await Process.start(bin, ['-D', '-e', '-f', config.path]);
      codeSshd!.stderr.drain<void>();
      codeSshd!.stdout.drain<void>();
      for (var i = 0; i < 50; i++) {
        try {
          (await Socket.connect('127.0.0.1', codePort)).destroy();
          return;
        } catch (_) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
      fail('sshd did not start');
    }

    setUp(() {
      codes = File('${tmp.path}/codes');
      if (codes.existsSync()) codes.deleteSync();
      // Two single-use codes; the time-based secret isn't used here.
      codes.writeAsStringSync('ABCDEFGHIJKLMNOPQRSTUVWXYZ\n" TOTP_AUTH\n12345678\n87654321\n');
      Process.runSync('chmod', ['400', codes.path]);
    });
    tearDown(() async {
      codeSshd?.kill();
      await codeSshd?.exitCode;
      codeSshd = null;
      final f = File('/etc/pam.d/sshsync-code-sshd');
      if (f.existsSync()) f.deleteSync();
    });

    final code = 'auth required $codeModule secret=';

    test('after the password: asked for in the server\'s words, password not reused', () async {
      await start('keyboard-interactive', ['auth required pam_unix.so', '$code${codes.path} user=root']);
      prompts.otherAnswers.add('12345678');
      final conn = await sshConnect(spec(p: codePort), mgr.knownHosts, prompts);
      expect(utf8.decode(await conn.client.run('echo in')).trim(), 'in');
      conn.close();
      expect(prompts.otherQuestions, ['Verification code:']);
      expect(prompts.passwordCalls, isEmpty, reason: 'the saved password answered the first question');

      // Not saved: the password is asked for once, then the code.
      prompts.passwordAnswer = pass;
      prompts.otherAnswers.add('87654321');
      (await sshConnect(spec(p: codePort, password: null), mgr.knownHosts, prompts)).close();
      expect(prompts.passwordCalls, [false]);
    });

    test('a server that only takes the password as an answer to its question', () async {
      await start('keyboard-interactive', ['auth required pam_unix.so']);
      (await sshConnect(spec(p: codePort), mgr.knownHosts, prompts)).close();
      expect(prompts.passwordCalls, isEmpty, reason: 'the saved one is right');

      prompts.passwordAnswer = pass;
      (await sshConnect(spec(p: codePort, password: 'wrong'), mgr.knownHosts, prompts)).close();
      expect(prompts.passwordCalls, [true]);
    });

    test('a wrong code says so and does not blame the password', () async {
      await start('keyboard-interactive', ['auth required pam_unix.so', '$code${codes.path} user=root']);
      prompts.otherAnswers.add('00000000');
      await expectLater(
          sshConnect(spec(p: codePort), mgr.knownHosts, prompts),
          throwsA(isA<SshFailure>()
              .having((e) => e.kind, 'kind', SshFailureKind.auth)
              .having((e) => e.message, 'message', contains('the code'))));
      expect(prompts.passwordCalls, isEmpty);
    });

    test('after a key: the saved password is never sent as the code', () async {
      final key = Keys.generateEd25519(c);
      final first = await sshConnect(spec(), mgr.knownHosts, prompts);
      await installPublicKey(first.client, key.publicLine);
      first.close();
      await start('publickey,keyboard-interactive', ['$code${codes.path} user=root']);
      for (final (order, answer) in [
        (AuthOrder.keyThenPassword, '12345678'),
        (AuthOrder.keyOnly, '87654321'),
      ]) {
        prompts.otherAnswers.add(answer);
        (await sshConnect(spec(p: codePort, key: key.privatePem, order: order), mgr.knownHosts, prompts)).close();
      }
      expect(prompts.otherQuestions, ['Verification code:', 'Verification code:']);
      expect(prompts.passwordCalls, isEmpty);
    });
  }, skip: File(codeModule).existsSync() ? null : 'needs libpam-google-authenticator');

  test('install key: a file with no line break at the end keeps its last key', () async {
    final old = Keys.generateEd25519(c, comment: 'old key');
    final added = Keys.generateEd25519(c, comment: 'new key');
    final auth = File('/home/$user/.ssh/authorized_keys');
    auth.parent.createSync(recursive: true);
    auth.writeAsStringSync(old.publicLine);
    Process.runSync('chown', ['-R', '$user:$user', auth.parent.path]);
    Process.runSync('chmod', ['700', auth.parent.path]);
    addTearDown(auth.deleteSync);

    final conn = await sshConnect(spec(), mgr.knownHosts, prompts);
    await installPublicKey(conn.client, added.publicLine);
    await installPublicKey(conn.client, added.publicLine);
    expect(auth.readAsStringSync(), '${old.publicLine}\n${added.publicLine}\n');

    // And an empty file gets no blank line.
    auth.writeAsStringSync('');
    await installPublicKey(conn.client, added.publicLine);
    expect(auth.readAsStringSync(), '${added.publicLine}\n');
    conn.close();
  });

  test('jump host: connects through another SSH hop', () async {
    final conn = await sshConnect(spec(jump: spec()), mgr.knownHosts, prompts);
    final out = utf8.decode(await conn.client.run('echo via-jump'));
    expect(out.trim(), 'via-jump');
    conn.close();
  });

  test('jump host: one behind another, and the failing one is named', () async {
    final id = store.put('credential', {'label': 'c', 'username': user, 'password': pass});
    Rec hop(String name, {String? jump, String? cred}) => store.get(store.put('host', {
          'nickname': name, 'hostname': '127.0.0.1', 'port': port,
          'credential_id': cred ?? id, 'jump_host_id': jump}))!;
    final outer = hop('outer'), inner = hop('inner', jump: outer.id);
    final target = ConnectSpec.fromHost(store, hop('target', jump: inner.id));
    expect(target.jump!.jump!.label, 'outer');
    final conn = await sshConnect(target, mgr.knownHosts, prompts);
    expect(conn.via!.via, isNotNull);
    expect(utf8.decode(await conn.client.run('echo deep')).trim(), 'deep');
    conn.close();

    // The jump host refuses its password: the question is about the jump
    // host, and the target's password is never asked for.
    final wrong = store.put('credential', {'label': 'w', 'username': user, 'password': 'wrong'});
    final bad = ConnectSpec.fromHost(store, hop('target2', jump: hop('bastion', cred: wrong).id));
    prompts.passwordCalls.clear();
    prompts.passwordAnswer = 'also wrong';
    await expectLater(sshConnect(bad, mgr.knownHosts, prompts),
        throwsA(isA<SshFailure>().having((e) => e.kind, 'kind', SshFailureKind.cancelled)));
    expect(prompts.labels.toSet(), {'bastion'});
  });

  group('a home address on another network', () {
    /// Direct connections and the VPN both end at the one sshd here; what
    /// differs is which key is trusted.
    Dial dial(List<String> log, {bool vpnWorks = true, void Function()? beforeVpn}) =>
        (host, p, {use = VpnUse.auto, avoidDirect = false}) async {
          if (!avoidDirect) {
            log.add('direct');
            return Dialed(await Socket.connect(host, p), unsure: true);
          }
          log.add('vpn');
          if (!vpnWorks) throw const VpnFailure(VpnTrouble.noAnswer, 'The home VPN does not answer.');
          beforeVpn?.call();
          return Dialed(await Socket.connect(host, p), viaVpn: true);
        };

    test('the trusted machine there: direct, and no questions', () async {
      final log = <String>[];
      final conn = await sshConnect(spec(), mgr.knownHosts, prompts, dial: dial(log));
      conn.close();
      expect(log, ['direct']);
      expect(conn.viaVpn, isFalse);
    });

    test('another machine there: nothing is asked or sent, and the VPN is used', () async {
      final right = fingerprintOf('ed25519');
      mgr.knownHosts.trust('127.0.0.1', port, 'ssh-ed25519', 'SHA256:another');
      prompts.hostKeyQuestions.clear();
      final log = <String>[];
      final conn = await sshConnect(spec(), mgr.knownHosts, prompts,
          dial: dial(log, beforeVpn: () => mgr.knownHosts.trust('127.0.0.1', port, 'ssh-ed25519', right)));
      conn.close();
      expect(log, ['direct', 'vpn']);
      expect(conn.viaVpn, isTrue);
      expect(prompts.hostKeyQuestions, isEmpty);
    });

    test('a key that really changed is still asked about', () async {
      for (final vpnWorks in [true, false]) {
        mgr.knownHosts.trust('127.0.0.1', port, 'ssh-ed25519', 'SHA256:another');
        prompts.hostKeyQuestions.clear();
        prompts.acceptHostKey = false;
        final log = <String>[];
        await expectLater(sshConnect(spec(), mgr.knownHosts, prompts, dial: dial(log, vpnWorks: vpnWorks)),
            throwsA(isA<SshFailure>().having((e) => e.kind, 'kind', SshFailureKind.hostKey)));
        expect(prompts.hostKeyQuestions.single.changed, isTrue);
        expect(log, vpnWorks ? ['direct', 'vpn'] : ['direct', 'vpn', 'direct']);
      }
    });
  });

  test('local, remote and dynamic forwards', () async {
    final echo = await ServerSocket.bind('127.0.0.1', 0);
    echo.listen((s) => s.listen((d) => s.add(utf8.encode('echo:${utf8.decode(d)}'))));
    addTearDown(echo.close);

    final s = mgr.open(spec(), forwards: [
      ForwardSpec('L', '127.0.0.1', 22931, '127.0.0.1', echo.port),
      ForwardSpec('R', '127.0.0.1', 22932, '127.0.0.1', echo.port),
      const ForwardSpec('D', '127.0.0.1', 22933),
      ForwardSpec('L', '127.0.0.1', echo.port, '127.0.0.1', 1),
    ]);
    for (var i = 0; i < 100 && (s.forwards.length < 4 || s.forwards.any((f) => !f.active && f.error == null)); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(s.state, SessionState.connected, reason: s.error);
    expect(s.forwards.take(3).map((f) => f.active), [true, true, true], reason: s.forwards.map((f) => f.error).join(','));
    expect(s.forwards[3].active, isFalse);
    expect(s.forwards[3].error, contains('not available'));

    Future<String> roundTrip(int p, String msg) async {
      final sock = await Socket.connect('127.0.0.1', p);
      sock.add(utf8.encode(msg));
      final reply = utf8.decode(await sock.first.timeout(const Duration(seconds: 10)));
      sock.destroy();
      return reply;
    }

    expect(await roundTrip(22931, 'L'), 'echo:L');
    expect(await roundTrip(22932, 'R'), 'echo:R');

    // SOCKS5 CONNECT through the dynamic forward.
    final socks = await Socket.connect('127.0.0.1', 22933);
    final it = StreamIterator(socks);
    socks.add([5, 1, 0]);
    await it.moveNext();
    expect(it.current, [5, 0]);
    socks.add([5, 1, 0, 1, 127, 0, 0, 1, echo.port >> 8, echo.port & 0xff]);
    await it.moveNext();
    expect(it.current[1], 0, reason: 'SOCKS connect succeeded');
    socks.add(utf8.encode('D'));
    await it.moveNext();
    expect(utf8.decode(it.current), 'echo:D');
    socks.destroy();

    s.disconnect();
    await expectLater(Socket.connect('127.0.0.1', 22931), throwsA(isA<SocketException>()));
  });
}
