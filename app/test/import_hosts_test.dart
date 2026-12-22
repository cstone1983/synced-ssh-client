import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshsync/main.dart';
import 'package:sshsync/services.dart';
import 'package:sshsync/ui/dialogs.dart';
import 'package:sshsync_core/sshsync_core.dart';

void main() {
  late App app;
  late Directory dir;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('sshsync_import');
    app = await App.start(DialogPrompts(navKey), directory: dir.path);
    await app.createVault('correct horse battery staple');
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Rec named(String nickname) => app.hosts.singleWhere((h) => h.str('nickname') == nickname);

  test('an imported host never gets the password of another login with the same name', () {
    final saved = app.store.put(RecordType.credential, {'label': 'root', 'username': 'root', 'password': 's3cret'});
    app.store.put(RecordType.host, {'nickname': 'mine', 'hostname': '10.0.0.1', 'port': 22, 'credential_id': saved});

    final items = parseSshConfig('Host new\n  HostName 203.0.113.9\n  User root\nHost other\n  HostName 203.0.113.10\n  User root\n');
    expect(app.importHosts(items), 2);
    final spec = ConnectSpec.fromHost(app.store, named('new'));
    expect(spec.username, 'root');
    expect(spec.password, isNull);
    expect(named('new').str('credential_id'), isNot(saved));
    expect(named('other').str('credential_id'), named('new').str('credential_id'), reason: 'one login for the import');
    expect(app.credentials.map((c) => c.str('label')).toSet(), hasLength(2), reason: 'told apart in the list');

    // A later import can share that one: it holds no password.
    app.importHosts(parseSshConfig('Host third\n  HostName 203.0.113.11\n  User root\n'));
    expect(named('third').str('credential_id'), named('new').str('credential_id'));
  });

  test('a key imported along with a host is linked to that host only', () {
    final key = app.store.put(RecordType.credential, {'label': 'k', 'username': 'root', 'private_key': 'pem'});
    final items = parseSshConfig('Host a\n  HostName 203.0.113.9\n  User root\nHost b\n  HostName 203.0.113.10\n  User root\n');
    app.importHosts(items, logins: {items.first: key});
    expect(named('a').str('credential_id'), key);
    expect(named('b').str('credential_id'), isNot(key));
  });

  test('jump hosts: linked when already saved, noted when unknown', () {
    final bastion = app.store.put(RecordType.host, {'nickname': 'My bastion', 'hostname': '198.51.100.1', 'port': 22});
    final items = parseSshConfig('''
Host bastion
  HostName 198.51.100.1
Host web
  HostName 10.0.0.5
  ProxyJump bastion
Host db
  HostName 10.0.0.6
  ProxyJump gone.example
''');
    expect(app.importHosts(items), 2);
    expect(named('web').str('jump_host_id'), bastion);
    expect(named('db').get<String>('jump_host_id'), isNull);
    expect(named('db').str('notes'), contains('gone.example'));

    // Importing a jump host by the name it has here.
    app.importHosts(parseSshConfig('Host mail\n  HostName 10.0.0.7\n  ProxyJump 198.51.100.1\n'));
    expect(named('mail').str('jump_host_id'), bastion);
  });
}
