import 'dart:convert';
import 'dart:typed_data';

import '../crypto/crypto.dart';
import '../vault/vault.dart';
import 'api.dart';

/// A file in an app's private cloud folder.
class CloudFile {
  final String id, name;
  final Map<String, String> props;
  final int size;
  final DateTime? modified;
  const CloudFile(this.id, this.name,
      {this.props = const {}, this.size = 0, this.modified});
}

/// The file was not there (deleted since it was listed).
class CloudNotFound implements Exception {
  final String id;
  CloudNotFound(this.id);
  @override
  String toString() => 'CloudNotFound($id)';
}

/// What cloud sync needs from a storage provider: one private folder of
/// small files that only this app can see. Google Drive's app data folder
/// is the first; Dropbox's and OneDrive's app folders fit the same shape.
///
/// Nothing here needs atomic or exclusive writes: every device only ever
/// writes its own files, so devices never race each other for a name.
abstract class CloudFiles {
  Future<List<CloudFile>> list();
  Future<Uint8List> read(String id);
  Future<CloudFile> create(String name, Uint8List data,
      {Map<String, String> props = const {}});
  Future<CloudFile> update(String id, Uint8List data,
      {Map<String, String>? props});
  Future<void> delete(String id);

  /// The provider's clock in unix ms on the last reply (0 if unknown).
  int get serverTime;
}

/// [SyncApi] on top of a private cloud folder, with no server of ours.
///
/// Layout (every name is `kind.device[.number]`):
///
/// * `log.D.N`: the N-th batch of record changes pushed by device D. Only D
///   writes D's files, so there is nothing to coordinate between devices.
/// * `snap.D.N`: D's own logs up to N folded into one file; D then deletes
///   those logs, so the folder doesn't grow without end.
/// * `dev.D`: D's name and platform, sealed with the vault's sync key.
/// * `rm.D`: "D was removed", sealed with the vault's sync key.
/// * `keyslot.D`: the passphrase-wrapped vault key, sealed under the sync
///   key (SK) exactly as on the server.
///
/// Records are the same ciphertext the server stores (sealed and padded with
/// the vault's sync key, bound to the record id). Merging is per field by
/// hybrid clock, so changes can be read in any order.
///
/// Trust: the folder is readable and writable by anyone who gets into the
/// Google account through this app. Nothing in it is believed unless it
/// opens with a key that never leaves the user's devices: records, device
/// names and removals need the vault key, the keyslot needs the sync key.
/// Someone with only the account can delete files (devices keep their own
/// copy and can upload it again) or add junk (it is skipped), but cannot
/// remove a device, replace the keyslot or change a host.
class CloudSyncApi implements SyncApi {
  final CloudFiles files;
  final String deviceId;
  final Vault vault;

  /// The sync key, to tell a real keyslot from a planted one. Null only in
  /// tests that don't use keyslots.
  final Uint8List? syncKey;
  final String deviceName, platform;

  /// Own logs kept before they are folded into a snapshot.
  final int compactAfter;

  /// Files read per pull call; more pages follow.
  final int readBudget;

  CloudSyncApi(this.files, this.deviceId, this.vault,
      {this.syncKey,
      this.deviceName = '',
      this.platform = '',
      this.compactAfter = 40,
      this.readBudget = 25}) {
    if (deviceId.isEmpty || deviceId.contains('.')) {
      throw ArgumentError.value(deviceId, 'deviceId');
    }
  }

  @override
  int get lastServerTime => files.serverTime;

  CryptoBox get _crypto => vault.crypto;

  static String logName(String d, int n) => 'log.$d.${_num(n)}';
  static String snapName(String d, int n) => 'snap.$d.${_num(n)}';
  static String _num(int n) => n.toString().padLeft(10, '0');

  // ---- listing ----

  Future<_Listing> _list() async => _Listing(await files.list());

  bool _removed(_Listing l, String d) {
    final f = l.rm[d];
    if (f == null) return false;
    return _opens(f, 'drive-remove|$d');
  }

  final _authentic = <String, bool>{};

  /// Whether a sealed marker file opens with the vault key. Cached per file
  /// version, since these files are read on every sync.
  Future<bool> _check(CloudFile f, String recordId) async {
    final key = '${f.id}|${f.modified?.millisecondsSinceEpoch}|${f.size}';
    final known = _authentic[key];
    if (known != null) return known;
    var ok = false;
    try {
      vault.openSync(recordId, await files.read(f.id));
      ok = true;
    } on CryptoException {
      ok = false;
    } on CloudNotFound {
      return false;
    }
    _authentic[key] = ok;
    return ok;
  }

  bool _opens(CloudFile f, String recordId) =>
      _authentic['${f.id}|${f.modified?.millisecondsSinceEpoch}|${f.size}'] ??
      false;

  Future<void> _checkMarkers(_Listing l) async {
    for (final e in l.rm.entries) {
      await _check(e.value, 'drive-remove|${e.key}');
    }
  }

  // ---- registration ----

  Uint8List _sealJson(String recordId, Map<String, Object?> j) =>
      vault.sealSync(recordId, Uint8List.fromList(utf8.encode(jsonEncode(j))));

  /// Writes this device's sealed name and platform, so other devices can
  /// list it. Done on the first sync and again after the folder was emptied.
  Future<void> register() async {
    final l = await _list();
    final data = _sealJson('drive-device|$deviceId', {
      'name': deviceName,
      'platform': platform,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
    final mine = l.dev[deviceId];
    if (mine == null) {
      await files.create('dev.$deviceId', data);
    } else {
      await files.update(mine.id, data);
    }
  }

  // ---- pull ----

  static Map<String, int> _parseCursor(String c) {
    if (c.isEmpty) return {};
    try {
      final j = jsonDecode(c) as Map<String, dynamic>;
      return {
        for (final e in (j['d'] as Map<String, dynamic>).entries)
          e.key: e.value as int
      };
    } catch (_) {
      // A server-style number or garbage: start over. Re-reading is safe.
      return {};
    }
  }

  static String _cursor(Map<String, int> m) => jsonEncode({'v': 1, 'd': m});

  @override
  Future<PullResult> pull(String since,
      {int limit = 200, ({String id, int seq})? check}) async {
    final l = await _list();
    await _checkMarkers(l);
    if (_removed(l, deviceId)) {
      throw ApiException(401, 'device_revoked',
          'This device was removed from sync on another device.');
    }
    final cur = _parseCursor(since);
    if (!l.dev.containsKey(deviceId)) {
      if (since.isNotEmpty) {
        // We synced here before and our own files are gone: the folder was
        // emptied (from another device, from Google account settings, or by
        // someone with the account). Don't guess: ask the user.
        throw ApiException(410, 'cloud_reset',
            'The SSH Sync data in Google Drive was deleted. Upload this '
            'device\'s copy again, or disconnect.');
      }
      await register();
    }

    final out = <RemoteChange>[];
    var budget = readBudget;
    final devices = {...l.logs.keys, ...l.snaps.keys}.toList()..sort();
    for (final d in devices) {
      if (d == deviceId || _removed(l, d)) continue;
      var from = cur[d] ?? 0;
      final logs = (l.logs[d] ?? const <int, List<CloudFile>>{})
          .entries
          .where((e) => e.key > from)
          .toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      final snaps = (l.snaps[d] ?? const <int, CloudFile>{})
          .entries
          .where((e) => e.key > from)
          .toList()
        ..sort((a, b) => a.key.compareTo(b.key));

      // The logs right after where we stopped were folded into a snapshot.
      if (snaps.isNotEmpty && (logs.isEmpty || logs.first.key != from + 1)) {
        final s = snaps.last;
        if (budget-- <= 0) return PullResult(out, _cursor(cur), true);
        final ok = await _readInto(s.value, s.key, out);
        if (!ok) return PullResult(out, _cursor(cur), true);
        from = cur[d] = s.key;
      }
      for (final e in logs) {
        if (e.key <= from) continue;
        for (final f in e.value) {
          if (budget-- <= 0) return PullResult(out, _cursor(cur), true);
          final ok = await _readInto(f, e.key, out);
          // Deleted since listing (folded into a snapshot): list again.
          if (!ok) return PullResult(out, _cursor(cur), true);
        }
        from = cur[d] = e.key;
      }
    }
    return PullResult(out, _cursor(cur), false);
  }

  /// Adds a file's changes to [out]. Returns false if the file is gone.
  Future<bool> _readInto(CloudFile f, int n, List<RemoteChange> out) async {
    final Uint8List bytes;
    try {
      bytes = await files.read(f.id);
    } on CloudNotFound {
      return false;
    }
    try {
      final j = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      if (j['v'] != 1) throw const FormatException('unknown version');
      for (final c in (j['changes'] as List).cast<Map<String, dynamic>>()) {
        out.add(RemoteChange(c['id'] as String, n, c['del'] as bool,
            base64.decode(c['b'] as String)));
      }
    } catch (_) {
      // Not written by SSH Sync. Count it as one unreadable change so the
      // user sees that something odd is in the folder; never stop on it.
      out.add(RemoteChange('unreadable-file', n, false, Uint8List(0)));
    }
    return true;
  }

  // ---- push ----

  static Uint8List _encode(Iterable<({String id, bool del, Uint8List blob})> c) =>
      Uint8List.fromList(utf8.encode(jsonEncode({
        'v': 1,
        'changes': [
          for (final x in c) {'id': x.id, 'del': x.del, 'b': base64.encode(x.blob)}
        ],
      })));

  @override
  Future<List<PushResult>> push(List<PushItem> items) async {
    if (items.isEmpty) return const [];
    final l = await _list();
    final n = l.ownMax(deviceId) + 1;
    await files.create(
        logName(deviceId, n),
        _encode([
          for (final i in items) (id: i.id, del: i.deleted, blob: i.blob)
        ]));
    final results = [for (final i in items) PushResult(i.id, true, n, null)];
    final ownLogs = (l.logs[deviceId]?.length ?? 0) + 1;
    if (ownLogs > compactAfter) {
      try {
        await compact();
      } catch (_) {
        // Best effort: the logs are still there and still correct.
      }
    }
    return results;
  }

  /// Folds this device's own logs (and its last snapshot) into one new
  /// snapshot, then deletes what it replaces. Every file folded was written
  /// by this device in order, so the latest version of each record already
  /// contains the earlier ones and nothing is lost.
  Future<void> compact() async {
    final l = await _list();
    final logs = (l.logs[deviceId] ?? const <int, List<CloudFile>>{})
        .entries
        .toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    if (logs.isEmpty) return;
    final snaps = (l.snaps[deviceId] ?? const <int, CloudFile>{})
        .entries
        .toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    final latest = <String, RemoteChange>{};
    final sources = <CloudFile>[
      if (snaps.isNotEmpty) snaps.last.value,
      for (final e in logs) ...e.value,
    ];
    for (final f in sources) {
      final changes = <RemoteChange>[];
      if (!await _readInto(f, 0, changes)) return;
      for (final c in changes) {
        if (c.id != 'unreadable-file') latest[c.id] = c;
      }
    }
    final top = logs.last.key;
    await files.create(
        snapName(deviceId, top),
        _encode([
          for (final c in latest.values) (id: c.id, del: c.deleted, blob: c.blob)
        ]));
    for (final f in [for (final s in snaps) s.value, for (final e in logs) ...e.value]) {
      try {
        await files.delete(f.id);
      } on CloudNotFound {
        // Already gone.
      }
    }
  }

  // ---- keyslot ----

  @override
  Future<RemoteKeyslot?> getKeyslot() async {
    final l = await _list();
    return _newestKeyslot(l);
  }

  Future<RemoteKeyslot?> _newestKeyslot(_Listing l) async {
    final slots = l.keyslots.values.toList()
      ..sort((a, b) => _ver(b).compareTo(_ver(a)));
    for (final f in slots) {
      final Uint8List blob;
      try {
        blob = await files.read(f.id);
      } on CloudNotFound {
        continue;
      }
      final sk = syncKey;
      if (sk != null) {
        try {
          SyncKey.openKeyslot(_crypto, sk, blob);
        } catch (_) {
          // Not sealed with this vault's sync key: planted or foreign. Skip
          // it rather than let it hide the real one.
          continue;
        }
      }
      return RemoteKeyslot(_ver(f), blob);
    }
    return null;
  }

  static int _ver(CloudFile f) => int.tryParse(f.props['ver'] ?? '') ?? 0;

  @override
  Future<int> putKeyslot(int baseVersion, Uint8List blob) async {
    final l = await _list();
    final current = await _newestKeyslot(l);
    if (current != null && current.version != baseVersion) {
      throw ApiException(409, 'version_conflict',
          'The keyslot changed on another device.');
    }
    final now = files.serverTime > 0
        ? files.serverTime
        : DateTime.now().millisecondsSinceEpoch;
    final ver = now > baseVersion ? now : baseVersion + 1;
    final props = {'ver': '$ver'};
    final mine = l.keyslots[deviceId];
    if (mine == null) {
      await files.create('keyslot.$deviceId', blob, props: props);
    } else {
      await files.update(mine.id, blob, props: props);
    }
    // Older keyslots open with the old passphrase; remove them, as the
    // server does by replacing its single copy.
    for (final e in l.keyslots.entries) {
      if (e.key == deviceId) continue;
      try {
        await files.delete(e.value.id);
      } on CloudNotFound {
        // Fine.
      }
    }
    return ver;
  }

  // ---- devices ----

  @override
  Future<List<DeviceInfo>> devices() async {
    final l = await _list();
    await _checkMarkers(l);
    final out = <DeviceInfo>[];
    for (final e in l.dev.entries) {
      final d = e.key;
      Map<String, dynamic> j;
      try {
        j = jsonDecode(utf8.decode(
                vault.openSync('drive-device|$d', await files.read(e.value.id))))
            as Map<String, dynamic>;
      } catch (_) {
        continue; // Not one of ours.
      }
      int? lastSeen;
      for (final f in l.byDevice[d] ?? const <CloudFile>[]) {
        final m = f.modified?.millisecondsSinceEpoch;
        if (m != null && (lastSeen == null || m > lastSeen)) lastSeen = m;
      }
      out.add(DeviceInfo(
          d,
          j['name'] as String? ?? '',
          j['platform'] as String? ?? '',
          j['created_at'] as int? ?? 0,
          lastSeen,
          _removed(l, d),
          d == deviceId));
    }
    return out;
  }

  /// Marks [id] as removed. The removed device stops syncing when it sees
  /// this, and the others stop reading its files. It is a marker, not a
  /// lock: the removed device still holds the vault key, so this doesn't
  /// stop a stolen device on its own (that needs a new vault key).
  @override
  Future<void> revokeDevice(String id) async {
    if (id.isEmpty || id.contains('.')) throw ArgumentError.value(id, 'id');
    final l = await _list();
    final data = _sealJson('drive-remove|$id',
        {'by': deviceId, 'at': DateTime.now().millisecondsSinceEpoch});
    final existing = l.rm[id];
    if (existing == null) {
      await files.create('rm.$id', data);
    } else {
      await files.update(existing.id, data);
    }
  }

  /// No tokens: Google's own sign-in is the access control.
  @override
  Future<String> rotateToken() async => '';

  /// No codes: another device joins by signing in to the same Google
  /// account and entering the sync key and passphrase.
  @override
  Future<({String code, int expiresAt})> createEnrollmentCode() async =>
      throw ApiException(400, 'not_available',
          'Google Drive sync needs no pairing code.');

  /// Deletes every SSH Sync file in the folder, for every device.
  Future<int> deleteEverything() async {
    final all = await files.list();
    for (final f in all) {
      try {
        await files.delete(f.id);
      } on CloudNotFound {
        // Fine.
      }
    }
    return all.length;
  }
}

class _Listing {
  final logs = <String, Map<int, List<CloudFile>>>{};
  final snaps = <String, Map<int, CloudFile>>{};
  final dev = <String, CloudFile>{};
  final rm = <String, CloudFile>{};
  final keyslots = <String, CloudFile>{};
  final byDevice = <String, List<CloudFile>>{};

  _Listing(List<CloudFile> files) {
    for (final f in files) {
      final p = f.name.split('.');
      if (p.length < 2 || p[1].isEmpty) continue;
      final d = p[1];
      switch (p) {
        case ['log', _, final String n] when int.tryParse(n) != null:
          ((logs[d] ??= {})[int.parse(n)] ??= []).add(f);
        case ['snap', _, final String n] when int.tryParse(n) != null:
          (snaps[d] ??= {})[int.parse(n)] = f;
        case ['dev', _]:
          dev[d] = f;
        case ['rm', _]:
          rm[d] = f;
        case ['keyslot', _]:
          keyslots[d] = f;
        default:
          continue;
      }
      if (p[0] != 'rm') (byDevice[d] ??= []).add(f);
    }
  }

  int ownMax(String d) {
    var m = 0;
    for (final n in [...?logs[d]?.keys, ...?snaps[d]?.keys]) {
      if (n > m) m = n;
    }
    return m;
  }
}
