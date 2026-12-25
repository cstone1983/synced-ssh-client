import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sshsync_core/sshsync_core.dart';

import 'fake_server.dart';

/// [FakeServer] behind the real server's HTTP calls, for tests that go
/// through [HttpSyncApi]. Any code enrolls; a device's token is its id.
class FakeHttpServer {
  final store = FakeServer();
  final devices = <String>[];

  /// The waiting list, as the server's JSON.
  final suggested = <Map<String, Object?>>[];

  /// Behave like a server from before suggested hosts.
  bool noSuggestions = false;
  final requests = <String>[];

  http.Client client() => MockClient(_handle);

  int calls(String request) => requests.where((r) => r.startsWith(request)).length;

  Map<String, Object?> suggest(int n, String name, String hostname,
      {int port = 22, String username = '', String login = ''}) {
    final h = {
      'id': '00000000-0000-4000-8000-${n.toString().padLeft(12, '0')}',
      'name': name,
      'hostname': hostname,
      'port': port,
      'username': username,
      'login': login,
      'created_at': 1798000000000 + n,
    };
    suggested.add(h);
    return h;
  }

  http.Response _json(Object j, [int status = 200]) => http.Response(
      jsonEncode(j), status,
      headers: {'content-type': 'application/json; charset=utf-8'});

  http.Response _error(int status, String code, [Map<String, Object?> extra = const {}]) => _json({
        'error': {'code': code, 'message': code, ...extra}
      }, status);

  Map<String, Object?> _change(RemoteChange c) =>
      {'id': c.id, 'seq': c.seq, 'deleted': c.deleted, 'blob': base64.encode(c.blob)};

  Future<http.Response> _handle(http.Request rq) async {
    if (store.offline) throw http.ClientException('offline');
    final path = rq.url.path;
    requests.add('${rq.method} $path');
    final body = rq.body.isEmpty ? const <String, dynamic>{} : jsonDecode(rq.body) as Map<String, dynamic>;
    if (path == '/v1/enroll') {
      final id = 'device-${devices.length + 1}';
      devices.add(id);
      return _json({'device_id': id, 'token': id, 'vault_id': 'v', 'protocol': 1}, 201);
    }
    final token = (rq.headers['authorization'] ?? '').replaceFirst('Bearer ', '');
    if (!devices.contains(token)) return _error(401, 'unauthorized');
    if (store.revoked.contains(token)) return _error(401, 'device_revoked');
    final api = store.client(token);
    switch ((rq.method, path)) {
      case ('GET', '/v1/keyslot'):
        final k = await api.getKeyslot();
        return k == null ? _error(404, 'not_found') : _json({'version': k.version, 'blob': base64.encode(k.blob)});
      case ('PUT', '/v1/keyslot'):
        try {
          return _json({'version': await api.putKeyslot(body['base_version'] as int, base64.decode(body['blob'] as String))});
        } on ApiException catch (e) {
          return _error(e.status, e.code);
        }
      case ('GET', '/v1/pull'):
        final r = await api.pull(rq.url.queryParameters['since']!);
        return _json({
          'changes': [for (final c in r.changes) _change(c)],
          'cursor': int.parse(r.cursor),
          'has_more': r.hasMore,
          'head': r.head,
          'went_back': r.wentBack,
        });
      case ('POST', '/v1/push'):
        final r = await api.push([
          for (final c in (body['changes'] as List).cast<Map>())
            PushItem(c['id'] as String, c['base_seq'] as int, c['deleted'] as bool, base64.decode(c['blob'] as String))
        ]);
        return _json({
          'results': [
            for (final x in r)
              x.ok ? {'id': x.id, 'status': 'ok', 'seq': x.seq} : {..._change(x.current!), 'status': 'conflict'}
          ]
        });
      case ('GET', '/v1/suggested-hosts') when !noSuggestions:
        return _json({'hosts': suggested});
      case ('DELETE', _) when path.startsWith('/v1/suggested-hosts/') && !noSuggestions:
        final n = suggested.length;
        suggested.removeWhere((h) => path.endsWith('/${h['id']}'));
        return _json({'removed': suggested.length < n});
      case ('GET', '/v1/devices'):
        return _json({
          'devices': [
            for (final d in devices)
              {
                'id': d,
                'name': 'name of $d',
                'platform': 'android',
                'created_at': 1798000000000,
                'last_seen_at': 1798000000000,
                'revoked': store.revoked.contains(d),
                'current': d == token,
              }
          ]
        });
      case ('DELETE', _) when path.startsWith('/v1/devices/'):
        await api.revokeDevice(path.split('/').last);
        return _json({'revoked': true});
    }
    return _error(404, 'not_found');
  }
}
