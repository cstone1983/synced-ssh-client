import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:sshsync_core/sshsync_core.dart';
import 'package:test/test.dart';

/// A server that starts a reply and never finishes it, as when a phone
/// leaves Wi-Fi halfway through.
void main() {
  late HttpServer server;
  var stall = true;
  const silence = Duration(milliseconds: 300), soon = Duration(seconds: 5);

  setUp(() async {
    stall = true;
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((req) async {
      await req.drain<void>();
      final res = req.response..bufferOutput = false;
      if (stall) {
        res.contentLength = 1000;
        res.write('{"changes": [');
        await res.flush();
        return;
      }
      if (req.uri.path == '/v1/keyslot') {
        res.statusCode = 404;
        res.write('{"error": {"code": "not_found", "message": "none"}}');
      } else {
        // Slower in total than the limit, but never silent for that long.
        for (final part in ['{"changes": [], ', '"cursor": 0, ', '"has_more": ', 'false}']) {
          res.write(part);
          await res.flush();
          await Future<void>.delayed(const Duration(milliseconds: 120));
        }
      }
      await res.close();
    });
  });
  tearDown(() => server.close(force: true));

  test('sync gives up on a reply that stops halfway, and works next time', () async {
    final v = Vault(await SodiumCrypto.load());
    await v.create('p', params: KdfParams.fast);
    final api = HttpSyncApi('http://127.0.0.1:${server.port}', 't', timeout: silence);
    addTearDown(api.close);
    final engine = SyncEngine(Store.memory(v), api);

    expect(await engine.syncOnce().timeout(soon), isFalse);
    expect(engine.current.phase, SyncPhase.offline);

    stall = false;
    expect(await engine.syncOnce().timeout(soon), isTrue);
    expect(engine.current.phase, SyncPhase.idle);
  });

  test('Drive gives up the same way', () async {
    final files = DriveFiles(({refresh = false}) async => 'good',
        client: _Redirect(server.port), timeout: silence);
    addTearDown(files.close);
    await expectLater(files.list().timeout(soon), throwsA(isA<OfflineException>()));
  });
}

/// Sends what is meant for Google to the test server.
class _Redirect extends http.BaseClient {
  final int port;
  final _inner = http.Client();
  _Redirect(this.port);
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => _inner.send(
      http.Request(request.method, Uri.parse('http://127.0.0.1:$port/drive')));
  @override
  void close() => _inner.close();
}
