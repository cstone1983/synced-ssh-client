import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// An in-memory Google Drive app data folder behind the real Drive v3 REST
/// endpoints that [DriveFiles] calls: list (with paging), get media,
/// multipart create and update, delete. Enough to run real sync over it.
class FakeDrive {
  final files = <String, FakeDriveFile>{};
  var _ids = 0;
  var _clock = DateTime.utc(2026, 12, 4, 12).millisecondsSinceEpoch;

  /// Valid access tokens; anything else gets 401.
  final tokens = <String>{'good'};
  bool offline = false;

  /// Return this status for the next N requests (e.g. 503).
  int failNext = 0, failStatus = 503;
  int requests = 0, listCalls = 0;

  /// Files per list page, to exercise nextPageToken.
  int pageSize = 1000;

  http.Client client() => MockClient(_handle);

  Map<String, Object?> _meta(FakeDriveFile f) => {
        'id': f.id,
        'name': f.name,
        'size': '${f.data.length}',
        'modifiedTime': DateTime.fromMillisecondsSinceEpoch(f.modified, isUtc: true)
            .toIso8601String(),
        if (f.props.isNotEmpty) 'appProperties': f.props,
      };

  http.Response _json(Object j, [int status = 200]) => http.Response(
      jsonEncode(j), status,
      headers: {'content-type': 'application/json', 'date': 'Fri, 04 Dec 2026 12:00:00 GMT'});

  http.Response _err(int status, String reason) => _json({
        'error': {
          'code': status,
          'message': reason,
          'errors': [
            {'reason': reason}
          ]
        }
      }, status);

  Future<http.Response> _handle(http.Request req) async {
    requests++;
    if (offline) throw http.ClientException('offline');
    if (failNext > 0) {
      failNext--;
      return _err(failStatus, 'backendError');
    }
    final auth = req.headers['authorization'] ?? '';
    if (!tokens.contains(auth.replaceFirst('Bearer ', ''))) {
      return _err(401, 'authError');
    }
    final u = req.url;
    final seg = u.pathSegments;
    final upload = seg.isNotEmpty && seg.first == 'upload';
    final id = seg.length > (upload ? 4 : 3) ? seg.last : null;

    if (req.method == 'GET' && id == null) {
      listCalls++;
      if (u.queryParameters['spaces'] != 'appDataFolder') {
        return _err(403, 'appdata only');
      }
      final all = files.values.toList()..sort((a, b) => a.id.compareTo(b.id));
      final start = int.tryParse(u.queryParameters['pageToken'] ?? '') ?? 0;
      final page = all.skip(start).take(pageSize).toList();
      final next = start + page.length;
      return _json({
        'files': [for (final f in page) _meta(f)],
        if (next < all.length) 'nextPageToken': '$next',
      });
    }
    if (req.method == 'GET') {
      final f = files[id];
      if (f == null) return _err(404, 'notFound');
      if (u.queryParameters['alt'] != 'media') return _json(_meta(f));
      return http.Response.bytes(f.data, 200);
    }
    if (req.method == 'DELETE') {
      return files.remove(id) == null ? _err(404, 'notFound') : http.Response('', 204);
    }
    if (req.method == 'POST' || req.method == 'PATCH') {
      final (meta, data) = _parseMultipart(req);
      if (req.method == 'POST') {
        if ((meta['parents'] as List?)?.contains('appDataFolder') != true) {
          return _err(400, 'must be in appDataFolder');
        }
        final f = FakeDriveFile('f${++_ids}', meta['name'] as String, data,
            {for (final e in ((meta['appProperties'] as Map?) ?? {}).entries) '${e.key}': '${e.value}'},
            _clock += 1000);
        files[f.id] = f;
        return _json(_meta(f));
      }
      final f = files[id];
      if (f == null) return _err(404, 'notFound');
      f.data = data;
      f.modified = _clock += 1000;
      final p = meta['appProperties'] as Map?;
      if (p != null) {
        for (final e in p.entries) {
          f.props['${e.key}'] = '${e.value}';
        }
      }
      return _json(_meta(f));
    }
    return _err(400, 'unsupported');
  }

  /// Splits a multipart/related body into its JSON metadata and its data.
  (Map<String, dynamic>, Uint8List) _parseMultipart(http.Request req) {
    final ct = req.headers['content-type'] ?? '';
    final boundary = RegExp(r'boundary=(\S+)').firstMatch(ct)!.group(1)!;
    final body = req.bodyBytes;
    final text = latin1.decode(body);
    final parts = text.split('--$boundary');
    // parts: ['', meta, data, '--\r\n']
    String content(String part) {
      final i = part.indexOf('\r\n\r\n');
      var c = part.substring(i + 4);
      if (c.endsWith('\r\n')) c = c.substring(0, c.length - 2);
      return c;
    }

    final meta = jsonDecode(utf8.decode(latin1.encode(content(parts[1])))) as Map<String, dynamic>;
    final data = Uint8List.fromList(latin1.encode(content(parts[2])));
    return (meta, data);
  }

  /// Everything stored, as text, to check that nothing readable is there.
  String dump() => [
        for (final f in files.values) ...[f.name, jsonEncode(f.props), latin1.decode(f.data)]
      ].join('\n');

  List<String> names() => [for (final f in files.values) f.name]..sort();
}

class FakeDriveFile {
  final String id, name;
  Uint8List data;
  final Map<String, String> props;
  int modified;
  FakeDriveFile(this.id, this.name, this.data, this.props, this.modified);
}
