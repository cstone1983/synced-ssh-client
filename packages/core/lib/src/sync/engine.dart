import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../crypto/crypto.dart';
import '../store/schema.dart';
import '../store/store.dart';
import '../vault/vault.dart';
import 'api.dart';
import 'hlc.dart';
import 'merge.dart';

enum SyncPhase { idle, syncing, offline, error, revoked }

class SyncStatus {
  final SyncPhase phase;
  final int? lastSuccessMs;
  final String? error;

  /// The server's or cloud's error code for [error], when it gave one, such
  /// as 'cloud_reset' when the cloud copy was deleted.
  final String? errorCode;

  /// When this device last found the server gone back to an older copy
  /// (restored from a backup) and sent its own copy again, in ms.
  final int? serverRestoredMs;
  final int pending;

  /// Server time minus device time, in ms (null if unknown).
  final int? clockSkewMs;

  /// Blobs from the server that could not be decrypted in the last run.
  final int unreadable;

  /// The server's keyslot could not be opened with this device's sync key in
  /// the last run. Records still sync; passphrase changes from other devices
  /// cannot reach this one, and this one's are not uploaded, until it is fixed.
  final bool keyslotUnreadable;
  const SyncStatus(this.phase,
      {this.lastSuccessMs,
      this.error,
      this.errorCode,
      this.serverRestoredMs,
      this.pending = 0,
      this.clockSkewMs,
      this.unreadable = 0,
      this.keyslotUnreadable = false});

  bool get clockWarning => clockSkewMs != null && clockSkewMs!.abs() > 5 * 60000;
}

/// Exchanges changes with the sync server. Entirely optional: nothing else
/// in the app depends on it, and every failure leaves local data untouched.
class SyncEngine {
  final Store store;
  final SyncApi api;

  /// Sync key. When present, the passphrase-wrapped vault key is kept on the
  /// server sealed under it, so other devices can enroll.
  final Uint8List? syncKey;

  final _status = StreamController<SyncStatus>.broadcast();
  late SyncStatus current;
  Future<bool>? _running;
  Timer? _timer, _debounce;
  StreamSubscription<void>? _sub;
  int _failures = 0;
  DateTime _notBefore = DateTime.fromMillisecondsSinceEpoch(0);

  SyncEngine(this.store, this.api, {this.syncKey}) {
    current = SyncStatus(SyncPhase.idle,
        lastSuccessMs: int.tryParse(store.kvGet('sync_last_success') ?? ''),
        pending: store.pendingCount);
  }

  Vault get _vault => store.vault;
  CryptoBox get _crypto => _vault.crypto;
  Stream<SyncStatus> get status => _status.stream;

  void _set(SyncPhase phase,
      {String? error,
      String? errorCode,
      int unreadable = 0,
      bool keyslotUnreadable = false}) {
    final skew = api.lastServerTime == 0
        ? current.clockSkewMs
        : api.lastServerTime - DateTime.now().millisecondsSinceEpoch;
    current = SyncStatus(phase,
        lastSuccessMs: int.tryParse(store.kvGet('sync_last_success') ?? ''),
        error: error,
        errorCode: errorCode,
        serverRestoredMs: int.tryParse(store.kvGet('server_restored') ?? ''),
        pending: store.pendingCount,
        clockSkewMs: skew,
        unreadable: unreadable,
        keyslotUnreadable: keyslotUnreadable);
    if (!_status.isClosed) _status.add(current);
  }

  /// Sync on a timer and shortly after local changes, with backoff on failure.
  void start({Duration interval = const Duration(seconds: 60)}) {
    stop();
    _timer = Timer.periodic(interval, (_) => _auto());
    _sub = store.changes.listen((_) {
      if (_running != null || store.pendingCount == 0) return;
      _debounce?.cancel();
      _debounce = Timer(const Duration(seconds: 2), _auto);
    });
    _auto();
  }

  /// [_running] is a [lookFor], not a sync.
  bool _looking = false;

  void _auto() {
    if (DateTime.now().isBefore(_notBefore)) return;
    syncOnce();
  }

  void stop() {
    _timer?.cancel();
    _debounce?.cancel();
    _sub?.cancel();
    _timer = _debounce = null;
    _sub = null;
  }

  void dispose() {
    stop();
    _status.close();
  }

  /// One full cycle: keyslot, pull, push. Returns true on success. Safe to
  /// call at any time; concurrent calls share one run.
  Future<bool> syncOnce() {
    final busy = _running;
    // Looking is not syncing: wait for it, then sync.
    if (busy != null && _looking) return busy.then((_) => syncOnce());
    return _running ??= _run().whenComplete(() => _running = null);
  }

  Future<bool> _run() => _attempt(() async {
        final keyslotOk = await _syncKeyslot();
        final unreadable = await _pull();
        await _push();
        store.kvSet('sync_last_success',
            '${DateTime.now().millisecondsSinceEpoch}');
        return (unreadable: unreadable, keyslotOk: keyslotOk);
      });

  /// Reads the changes since this was last called and keeps only the records
  /// [wanted] accepts; everything else is passed over, and nothing is
  /// uploaded. For a device that may not sync yet but has to notice
  /// something in the vault, such as Pro bought on another device. Where
  /// the next real sync starts reading does not move.
  Future<bool> lookFor(bool Function(RecState record) wanted) {
    if (_running != null) return _running!;
    _looking = true;
    return _running = _attempt(() async {
      var cursor = store.kvGet('look_cursor') ?? '';
      while (true) {
        final r = await api.pull(cursor);
        // A server restored from an older backup: read from the start.
        if (r.head != null && r.head! < (int.tryParse(cursor) ?? 0)) {
          cursor = '';
          store.kvSet('look_cursor', null);
          continue;
        }
        for (final c in r.changes) {
          _mergeChange(c, only: wanted);
        }
        cursor = r.cursor;
        store.kvSet('look_cursor', cursor);
        if (!r.hasMore) return (unreadable: 0, keyslotOk: true);
      }
    }).whenComplete(() {
      _running = null;
      _looking = false;
    });
  }

  Future<bool> _attempt(
      Future<({int unreadable, bool keyslotOk})> Function() work) async {
    if (!_vault.isUnlocked || current.phase == SyncPhase.revoked) return false;
    _set(SyncPhase.syncing);
    try {
      final done = await work();
      _failures = 0;
      _notBefore = DateTime.fromMillisecondsSinceEpoch(0);
      _set(SyncPhase.idle,
          unreadable: done.unreadable, keyslotUnreadable: !done.keyslotOk);
      return true;
    } on OfflineException catch (e) {
      _fail(SyncPhase.offline, e.message);
    } on ApiException catch (e) {
      if (e.isRevoked) {
        stop();
        _set(SyncPhase.revoked, error: 'This device was revoked.');
      } else {
        _fail(SyncPhase.error, e.message, code: e.code);
      }
    } on StateError catch (e) {
      // Vault locked mid-sync, or a vault mismatch. Not a secret.
      _fail(SyncPhase.error, e.message);
    } catch (e) {
      _fail(SyncPhase.error, 'Sync failed (${e.runtimeType})');
    }
    return false;
  }

  void _fail(SyncPhase phase, String message, {String? code}) {
    _failures++;
    final seconds = (5 * (1 << (_failures - 1).clamp(0, 6))).clamp(5, 300);
    _notBefore = DateTime.now().add(Duration(seconds: seconds));
    _set(phase, error: message, errorCode: code);
  }

  // ---- keyslot ----

  /// Mark the local keyslot as changed (after a passphrase change) so the
  /// next sync uploads it.
  static void markKeyslotChanged(Store store) =>
      store.kvSet('keyslot_dirty', '1');

  /// Returns false if the server's keyslot could not be opened. That is a
  /// warning, not a stop: records are sealed with the vault key, not the
  /// keyslot, so they keep syncing. Any device token can replace the keyslot,
  /// so a broken one must not be able to halt sync for everyone.
  Future<bool> _syncKeyslot() async {
    final sk = syncKey;
    if (sk == null || store.kvGet('keyslot') == null) return true;
    final remote = await api.getKeyslot();

    // Read after the wait: the passphrase may have changed meanwhile.
    final localText = store.kvGet('keyslot');
    if (localText == null) return true;
    final local = Keyslot.decode(localText);
    final known = int.tryParse(store.kvGet('keyslot_version') ?? '') ?? 0;
    final dirty = store.kvGet('keyslot_dirty') == '1';

    Future<bool> upload(int base, [Keyslot? raised]) async {
      final slot = raised ?? local;
      final v = await api.putKeyslot(
          base, SyncKey.sealKeyslot(_crypto, sk, slot));
      store.kvSet('keyslot_version', '$v');
      // Changed again during the upload: leave it marked, for the next sync.
      if (store.kvGet('keyslot') != localText) return true;
      if (raised != null) store.kvSet('keyslot', raised.encode());
      store.kvSet('keyslot_dirty', null);
      return true;
    }

    if (remote == null) return upload(0);
    if (remote.version == known && !dirty) return true;

    final Keyslot theirs;
    try {
      theirs = SyncKey.openKeyslot(_crypto, sk, remote.blob);
    } on CryptoException {
      // Keep using the local keyslot and leave the server's alone: it may
      // belong to someone else, so it is never overwritten from here.
      return false;
    } on FormatException {
      return false;
    } on TypeError {
      return false;
    }
    if (theirs.vaultId != local.vaultId) {
      throw StateError('The server belongs to a different vault.');
    }
    final ours = local.rev, other = theirs.rev;
    if (dirty) {
      // The change made here wins, and has to count as the newest.
      return upload(remote.version,
          other != null && other >= (ours ?? 0) ? local.withRev(other + 1) : null);
    }
    // An older keyslot than this device has: the server was restored from a
    // backup, or someone put an old one back. Taking it would bring back an
    // old passphrase, so send the current one instead. A keyslot from an app
    // that doesn't count changes can only be judged by the server's number.
    final older = ours != null && other != null && ours != other
        ? other < ours
        : remote.version < known;
    if (older) return upload(remote.version);
    // Passphrase was changed on another device: adopt its keyslot. The vault
    // key is unchanged, so nothing needs re-encrypting.
    store.kvSet('keyslot', theirs.encode());
    store.kvSet('keyslot_version', '${remote.version}', notify: true);
    return true;
  }

  // ---- pull / push ----

  /// Returns false if the blob could not be read. With [only], records it
  /// refuses are read but not kept.
  bool _mergeChange(RemoteChange c, {bool Function(RecState record)? only}) {
    final RecState remote;
    try {
      remote = RecState.decode(
          c.id, utf8.decode(_vault.openSync(c.id, c.blob)));
    } on CryptoException {
      return false;
    } on FormatException {
      return false;
    } on TypeError {
      return false;
    }
    if (only != null && !only(remote)) return true;
    final conflicts = store.mergeRemote(remote, serverSeq: c.seq);
    for (final f in conflicts) {
      _recordConflict(f);
    }
    return true;
  }

  void _recordConflict(FieldConflict f) {
    if (f.recordType == RecordType.conflict) return;
    final id = _vault.deterministicId(
        'conflict|${f.recordId}|${f.field}|${f.losingClock}');
    if (store.syncRow(id) != null) return;
    store.put(RecordType.conflict, id: id, {
      'kind': f.kind,
      'record_id': f.recordId,
      'record_type': f.recordType,
      'field': f.field,
      'winning_value': f.winningValue,
      'losing_value': f.losingValue,
      'snapshot': f.snapshot,
      'winning_device': Hlc.deviceOf(f.winningClock),
      'losing_device': Hlc.deviceOf(f.losingClock),
      'winning_at': Hlc.wallMs(f.winningClock),
      'losing_at': Hlc.wallMs(f.losingClock),
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  Future<int> _pull() async {
    var cursor = store.kvGet('sync_cursor') ?? '';
    var unreadable = 0;
    var restarted = false;
    if (store.kvGet('server_went_back') == '1') {
      restarted = true;
      cursor = _startOver();
    }
    var check = restarted ? null : store.latestServerRecord();
    while (true) {
      final r = await api.pull(cursor, check: check);
      check = null;
      if (!restarted && _wentBack(cursor, r)) {
        restarted = true;
        cursor = _startOver();
        unreadable = 0;
        continue;
      }
      for (final c in r.changes) {
        if (!_mergeChange(c)) unreadable++;
      }
      cursor = r.cursor;
      store.kvSet('sync_cursor', cursor);
      if (!r.hasMore) return unreadable;
    }
  }

  /// True when the server has gone back in time, which happens when it is
  /// restored from an older backup: it no longer has the newest record this
  /// device knows at that change number, its latest change number is below
  /// where this device had read up to, or it shows a record at an older
  /// version than this device already saw. Change numbers only ever grow
  /// otherwise. Only for a server that reports its latest number
  /// ([PullResult.head]); cloud storage has its own check.
  bool _wentBack(String cursor, PullResult r) {
    final head = r.head;
    if (head == null) return false;
    if (r.wentBack) return true;
    if (head < (int.tryParse(cursor) ?? 0)) return true;
    for (final c in r.changes) {
      final row = store.syncRow(c.id);
      if (row != null && c.seq < row.serverSeq) return true;
    }
    return false;
  }

  /// Read everything again from the start and send back what the server
  /// lost. Returns the cursor to pull from.
  String _startOver() {
    store.forgetServerSeqs();
    store.kvSet('sync_cursor', null);
    store.kvSet('server_went_back', null);
    store.kvSet('server_restored', '${DateTime.now().millisecondsSinceEpoch}');
    return '';
  }

  Future<void> _push() async {
    // Each round either cleans records or merges a newer server version, so
    // this terminates; the cap only guards against a misbehaving server.
    for (var round = 0; round < 50; round++) {
      final rows = store.dirtyRows();
      if (rows.isEmpty) return;
      final results = await api.push([
        for (final r in rows)
          PushItem(r.state.id, r.serverSeq, r.state.isDeleted,
              _vault.sealSync(r.state.id, utf8.encode(r.state.encode())))
      ]);
      final byId = {for (final r in rows) r.state.id: r};
      for (final res in results) {
        final row = byId[res.id];
        if (row == null) continue;
        if (res.ok) {
          store.markPushed(row.state, res.seq);
          continue;
        }
        if (res.seq < row.serverSeq) {
          // The server's copy is older than one this device already saw:
          // it went back to an older backup. Read everything again next time.
          store.kvSet('server_went_back', '1');
        }
        if (!_mergeChange(res.current!)) {
          // The server's copy is unreadable (not written by this vault) or
          // the server has no such record (seq 0, e.g. after a server
          // restore). Re-push on top of whatever it has.
          store.rebase(res.id, res.seq);
        }
      }
    }
    throw StateError('Sync did not settle; will retry.');
  }
}
