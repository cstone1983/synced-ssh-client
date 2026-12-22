import 'dart:convert';
import 'dart:io' show HttpDate;
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'api.dart';
import 'cloud.dart';

/// Returns an OAuth access token for the drive.appdata scope. With
/// [refresh], the last token was refused and a new one is needed.
typedef AccessToken = Future<String> Function({bool refresh});

/// [CloudFiles] on Google Drive's hidden app data folder, through the Drive
/// v3 REST API. Only the `drive.appdata` scope is used: the app can see its
/// own folder and nothing else in the user's Drive, and the user can't see
/// or edit the folder in Drive (they can only delete it, under Drive's
/// settings, Manage apps).
class DriveFiles implements CloudFiles {
  static const scope = 'https://www.googleapis.com/auth/drive.appdata';
  static final _api = Uri.parse('https://www.googleapis.com/drive/v3/files');
  static final _upload =
      Uri.parse('https://www.googleapis.com/upload/drive/v3/files');
  static const _fields = 'id,name,size,modifiedTime,appProperties';

  final AccessToken token;
  final http.Client _http;
  @override
  int serverTime = 0;

  /// How long Drive may stay silent, before its reply or during it.
  final Duration timeout;

  DriveFiles(this.token,
      {http.Client? client, this.timeout = const Duration(seconds: 30)})
      : _http = client ?? http.Client();

  void close() => _http.close();

  Future<http.Response> _send(
      String method, Uri uri, {Object? body, Map<String, String>? headers}) async {
    Future<http.Response> once(String t) async {
      final req = http.Request(method, uri)
        ..headers['authorization'] = 'Bearer $t'
        ..headers.addAll(headers ?? const {});
      if (body is Uint8List) {
        req.bodyBytes = body;
      } else if (body is String) {
        req.body = body;
      }
      try {
        return await sendWithin(_http, req, timeout);
      } catch (e) {
        // Never put the request (it carries the token) in the message.
        throw OfflineException('Google Drive unreachable (${e.runtimeType})');
      }
    }

    var res = await once(await token());
    if (res.statusCode == 401) res = await once(await token(refresh: true));
    final date = res.headers['date'];
    if (date != null) {
      try {
        serverTime = HttpDate.parse(date).millisecondsSinceEpoch;
      } catch (_) {}
    }
    if (res.statusCode >= 200 && res.statusCode < 300) return res;
    throw _error(res);
  }

  Exception _error(http.Response res) {
    String reason = '', message = '';
    try {
      final e = (jsonDecode(res.body) as Map<String, dynamic>)['error'] as Map;
      message = '${e['message'] ?? ''}';
      final errors = e['errors'];
      if (errors is List && errors.isNotEmpty) {
        reason = '${(errors.first as Map)['reason'] ?? ''}';
      }
    } catch (_) {}
    final s = res.statusCode;
    if (s == 404) return CloudNotFound('');
    if (s == 429 ||
        s >= 500 ||
        (s == 403 && (reason.contains('RateLimit') || reason.contains('rateLimit')))) {
      return OfflineException('Google Drive is busy; will retry.');
    }
    if (s == 403 && reason == 'storageQuotaExceeded') {
      return ApiException(s, 'drive_full', 'Your Google Drive is full.');
    }
    if (s == 401 || s == 403) {
      return ApiException(s, 'drive_access',
          'Google Drive refused access. Sign in to Google again under Sync.');
    }
    return ApiException(s, 'drive_$s',
        message.isEmpty ? 'Google Drive error $s' : 'Google Drive: $message');
  }

  static CloudFile _file(Map j) => CloudFile(
        j['id'] as String,
        j['name'] as String? ?? '',
        props: {
          for (final e in ((j['appProperties'] as Map?) ?? const {}).entries)
            '${e.key}': '${e.value}'
        },
        size: int.tryParse('${j['size'] ?? ''}') ?? 0,
        modified: DateTime.tryParse('${j['modifiedTime'] ?? ''}'),
      );

  @override
  Future<List<CloudFile>> list() async {
    final out = <CloudFile>[];
    String? page;
    do {
      final res = await _send(
          'GET',
          _api.replace(queryParameters: {
            'spaces': 'appDataFolder',
            'pageSize': '1000',
            'fields': 'nextPageToken,files($_fields)',
            'pageToken': ?page,
          }));
      final j = jsonDecode(res.body) as Map<String, dynamic>;
      out.addAll([for (final f in (j['files'] as List? ?? const [])) _file(f as Map)]);
      page = j['nextPageToken'] as String?;
    } while (page != null);
    return out;
  }

  @override
  Future<Uint8List> read(String id) async {
    try {
      final res = await _send('GET',
          _api.replace(path: '${_api.path}/$id', queryParameters: {'alt': 'media'}));
      return res.bodyBytes;
    } on CloudNotFound {
      throw CloudNotFound(id);
    }
  }

  static String _boundary() {
    final r = Random.secure();
    return 'sshsync${List.generate(24, (_) => r.nextInt(16).toRadixString(16)).join()}';
  }

  static Uint8List _multipart(String boundary, Map<String, Object?> meta, Uint8List data) {
    final b = BytesBuilder(copy: false)
      ..add(utf8.encode('--$boundary\r\n'
          'Content-Type: application/json; charset=UTF-8\r\n\r\n'
          '${jsonEncode(meta)}\r\n'
          '--$boundary\r\n'
          'Content-Type: application/octet-stream\r\n\r\n'))
      ..add(data)
      ..add(utf8.encode('\r\n--$boundary--\r\n'));
    return b.toBytes();
  }

  @override
  Future<CloudFile> create(String name, Uint8List data,
      {Map<String, String> props = const {}}) async {
    final boundary = _boundary();
    final res = await _send(
        'POST',
        _upload.replace(queryParameters: {'uploadType': 'multipart', 'fields': _fields}),
        body: _multipart(boundary, {
          'name': name,
          'parents': ['appDataFolder'],
          if (props.isNotEmpty) 'appProperties': props,
        }, data),
        headers: {'content-type': 'multipart/related; boundary=$boundary'});
    return _file(jsonDecode(res.body) as Map);
  }

  @override
  Future<CloudFile> update(String id, Uint8List data,
      {Map<String, String>? props}) async {
    final boundary = _boundary();
    try {
      final res = await _send(
          'PATCH',
          _upload.replace(
              path: '${_upload.path}/$id',
              queryParameters: {'uploadType': 'multipart', 'fields': _fields}),
          body: _multipart(boundary, {'appProperties': ?props}, data),
          headers: {'content-type': 'multipart/related; boundary=$boundary'});
      return _file(jsonDecode(res.body) as Map);
    } on CloudNotFound {
      throw CloudNotFound(id);
    }
  }

  @override
  Future<void> delete(String id) async {
    try {
      await _send('DELETE', _api.replace(path: '${_api.path}/$id'));
    } on CloudNotFound {
      throw CloudNotFound(id);
    }
  }
}
