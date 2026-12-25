import 'package:sshsync_core/sshsync_core.dart';
import 'package:test/test.dart';

import 'fake_http_server.dart';

void main() {
  Map<String, Object?> host([Map<String, Object?> change = const {}]) => {
        'id': '0b7f3c1e-1111-4222-8333-444455556666',
        'name': 'NAS',
        'hostname': '10.0.0.5',
        'port': 2222,
        'username': 'admin',
        'created_at': 1798000000000,
        ...change,
      };

  test('a plain host reads as the server sent it', () {
    final h = SuggestedHost.tryParse(host())!;
    expect((h.name, h.hostname, h.port, h.username, h.createdAt), ('NAS', '10.0.0.5', 2222, 'admin', 1798000000000));
    expect(h.address, 'admin@10.0.0.5:2222');
    for (final (change, address) in [
      ({'username': '', 'port': 22}, '10.0.0.5:22'),
      ({'username': null, 'port': 22}, '10.0.0.5:22'),
      ({'hostname': '2001:db8::1', 'port': 22}, 'admin@[2001:db8::1]:22'),
      ({'hostname': 'nas_1.lan'}, 'admin@nas_1.lan:2222'),
      ({'username': r'DOMAIN\chris'}, r'DOMAIN\chris@10.0.0.5:2222'),
      ({'name': 'Büro 🖥', 'created_at': null}, 'admin@10.0.0.5:2222'),
    ]) {
      expect(SuggestedHost.tryParse(host(change))?.address, address, reason: '$change');
    }
  });

  test('a login is a name, and older entries have none', () {
    expect(SuggestedHost.tryParse(host())!.login, '');
    expect(SuggestedHost.tryParse(host({'login': ' Homelab key '}))!.login, 'Homelab key');
    expect(SuggestedHost.tryParse(host())!.addressAs('root'), 'root@10.0.0.5:2222');
  });

  test('anything else is left out', () {
    for (final change in <Map<String, Object?>>[
      {'id': '../devices/self'},
      {'id': null},
      {'name': ''},
      {'name': '  '},
      {'name': 'n' * 129},
      {'name': 'NAS\u202Egnp'}, // right-to-left override
      {'name': 'NA\u200BS'}, // zero width space
      {'name': 'NAS\nroot'},
      {'name': 7},
      {'hostname': 'trusted.example@evil.example'},
      {'hostname': 'evil.example:22'},
      {'hostname': 'a b'},
      {'hostname': '-oProxyCommand=x'},
      {'hostname': '\u0435xample.com'}, // Cyrillic e
      {'hostname': 'fe80::1%eth0'},
      {'hostname': ':::'},
      {'hostname': ''},
      {'hostname': 'a' * 254},
      {'port': 0},
      {'port': 65536},
      {'port': '22'},
      {'port': null},
      {'username': 'root@10.0.0.6'},
      {'username': 'a b'},
      {'username': 5},
      {'login': 5},
      {'login': 'key\u200B'},
      {'login': 'n' * 129},
    ]) {
      expect(SuggestedHost.tryParse(host(change)), isNull, reason: '$change');
    }
    expect(SuggestedHost.tryParse('NAS'), isNull);
    expect(SuggestedHost.tryParse(null), isNull);
  });

  test('list and settle over HTTP, also with an older server', () async {
    final server = FakeHttpServer();
    final e = await HttpSyncApi.enroll('https://sync.test', 'x', 'pc', 'windows', client: server.client());
    final api = HttpSyncApi('https://sync.test', e.token, client: server.client());
    expect(await api.suggestedHosts(), isEmpty);

    final nas = server.suggest(1, 'NAS', '10.0.0.5');
    server.suggest(2, 'bad', 'root@10.0.0.6');
    server.suggest(3, 'web', 'web.example');
    expect((await api.suggestedHosts())!.map((h) => h.name), ['NAS', 'web']);
    await api.settleSuggestion(nas['id'] as String);
    await api.settleSuggestion(nas['id'] as String);
    expect((await api.suggestedHosts())!.map((h) => h.name), ['web']);

    for (var i = 10; i < 80; i++) {
      server.suggest(i, 'h$i', 'h$i.example');
    }
    expect(await api.suggestedHosts(), hasLength(SuggestedHost.maxShown));

    server.noSuggestions = true;
    expect(await api.suggestedHosts(), isNull);
    server.store.revoked.add(e.deviceId);
    await expectLater(api.suggestedHosts(), throwsA(isA<ApiException>().having((x) => x.isRevoked, 'revoked', isTrue)));
  });
}
