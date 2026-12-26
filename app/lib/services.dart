import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:homevpn/homevpn.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:sshsync_core/sshsync_core.dart';

import 'drive_auth.dart';
import 'platform.dart';
import 'pro.dart';

/// What came of asking for the finger. After anything but [reset], fingerprint
/// unlock is as it was; [reset] means that its key is gone for good.
enum BioUnlock { unlocked, cancelled, failed, reset }

/// App-wide services and state. One instance, created at startup.
class App extends ChangeNotifier {
  static late App i;

  final SodiumCrypto crypto;
  final Vault vault;
  final Store store;
  final SessionManager sessions;
  final SecureStore secure = secureForTests ?? SecureStore();
  late final SyncService sync = SyncService(this);

  /// WireGuard to the user's own network, for this app's connections.
  late final HomeVpn vpn = HomeVpn(store, vpnEngineForTests ?? const NativeTunnelEngine(),
      deviceName: () => deviceName, inUse: () => sessions.activeCount > 0)
    ..onChange = touch;
  late final ProService pro = ProService(store.kvGet, store.kvSet)
    ..onEntitlementChanged = (() => sync.onEntitlementChanged())
    ..onConfirmed = _sharePro;

  /// A build that sells Pro tells the vault's other devices about it, which
  /// is how the Windows app learns of a purchase made on the phone.
  void _sharePro(Entitlement e) {
    if (pro.tellsVault && vault.isUnlocked) SharedPro.publish(store, e);
  }

  /// Tests: a stand-in for the system's secure storage and fingerprint prompt.
  @visibleForTesting
  static SecureStore? secureForTests;

  /// Tests: a stand-in for the native WireGuard library.
  @visibleForTesting
  static TunnelEngine? vpnEngineForTests;

  /// What this device is called on the user's other devices.
  String get deviceName {
    final saved = store.kvGet('device_name');
    // What Android calls itself, and so an unchanged name from enrolling.
    if (saved != null && saved.isNotEmpty && saved != 'localhost') return saved;
    if (Platform.isAndroid) return 'phone';
    try {
      return Platform.localHostname;
    } catch (_) {
      return 'PC';
    }
  }

  /// Sessions that were open when the app last stopped unexpectedly.
  int interruptedSessions = 0;

  App._(this.crypto, this.vault, this.store, this.sessions) {
    store.changes.listen((_) => notifyListeners());
    // If the previous run ended with sessions still open, the OS (or a
    // crash) took them down. Remember that so the user can be told.
    interruptedSessions = int.tryParse(store.kvGet('open_sessions') ?? '') ?? 0;
    store.kvSet('open_sessions', '0');
    sessions.changes.listen((_) {
      store.kvSet('open_sessions', '${sessions.activeCount}');
      SessionKeeper.update(sessions.activeCount);
      vpn.letGo();
      notifyListeners();
    });
    sessions.dial = vpn.dial;
    SessionKeeper.onDisconnectAll = () {
      for (final s in sessions.sessions) {
        s.disconnect();
      }
    };
  }

  static Future<App> start(SshPrompts prompts, {String? directory}) async {
    final crypto = await SodiumCrypto.load();
    final vault = Vault(crypto);
    final dir = directory ?? (await getApplicationSupportDirectory()).path;
    Directory(dir).createSync(recursive: true);
    final store = Store.open('$dir/sshsync.db', vault);
    final app = i = App._(crypto, vault, store, SessionManager(store, prompts));
    app.pro.addListener(app.touch);
    unawaited(app.pro.start());
    if (Platform.isWindows) {
      // Windows Hello unlock was removed: drop any key an earlier build left.
      await app.secure.clearBiometricKey();
      if (store.kvGet('biometric') != null) store.kvSet('biometric', null);
    }
    return app;
  }

  /// Tell listeners something outside the store changed.
  void touch() => notifyListeners();

  // ---------------------------------------------------------------- vault

  Keyslot? get keyslot {
    final k = store.kvGet('keyslot');
    return k == null ? null : Keyslot.decode(k);
  }

  bool get hasVault => store.kvGet('keyslot') != null;
  bool get unlocked => vault.isUnlocked;
  bool get biometricEnabled => store.kvGet('biometric') == '1';

  Future<void> createVault(String passphrase) async {
    final slot = await vault.create(passphrase);
    store.kvSet('keyslot', slot.encode());
    _afterUnlock();
  }

  /// Throws [CryptoException] on a wrong passphrase and [KeyslotDamaged]
  /// when the passphrase is right but the key behind it is not this vault's.
  Future<void> unlock(String passphrase) async {
    await vault.unlock(keyslot!, passphrase);
    if (!_isThisVaultsKey()) {
      vault.lock();
      throw const KeyslotDamaged();
    }
    _afterUnlock();
  }

  /// Whether the vault is unlocked with the key its records were made with.
  bool _isThisVaultsKey() {
    final check = store.kvGet('key_check');
    if (check == null) return true;
    try {
      vault.openLocal('key_check', base64.decode(check));
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Why fingerprint unlock switched itself off: [BioRead.changed] or
  /// [BioRead.missing]. Kept until it is on again or the offer is declined.
  BioRead? get biometricLost => switch (store.kvGet('biometric_lost')) {
        'changed' => BioRead.changed,
        'missing' => BioRead.missing,
        _ => null,
      };

  void dismissBiometricLost() => store.kvSet('biometric_lost', null);

  Future<BioUnlock> unlockWithBiometrics() async {
    final r = await secure.readBiometricKey();
    if (r.state == BioRead.cancelled) return BioUnlock.cancelled;
    // Only a key that is gone for good turns the setting off. Anything else
    // passes, and the key is there the next time.
    if (r.state.lost) return _loseBiometric(r.state);
    if (r.state != BioRead.ok) return BioUnlock.failed;
    try {
      vault.unlockWithKey(base64.decode(r.key!));
      // Prove the stored key is this vault's key before trusting it.
      if (!_isThisVaultsKey()) throw const KeyslotDamaged();
    } catch (_) {
      vault.lock();
      return _loseBiometric(BioRead.missing);
    }
    _afterUnlock();
    return BioUnlock.unlocked;
  }

  Future<BioUnlock> _loseBiometric(BioRead why) async {
    await setBiometric(false);
    store.kvSet('biometric_lost', why.name, notify: true);
    return BioUnlock.reset;
  }

  void _afterUnlock() {
    if (store.kvGet('key_check') == null) {
      store.kvSet('key_check',
          base64.encode(vault.sealLocal('key_check', utf8.encode('ok'))));
    }
    _cacheSettings();
    // Before sync starts, so its first run takes it along.
    _sharePro(pro.entitlement);
    unawaited(pro.refreshIfStale());
    pro.readVault(store);
    sync.onUnlock();
    notifyListeners();
  }

  /// Wipes the vault key from memory. Open SSH sessions keep running.
  void lock() {
    if (!vault.isUnlocked) return;
    sync.onLock();
    vpn.beforeLock();
    vault.lock();
    vpn.letGo();
    notifyListeners();
  }

  Future<void> setBiometric(bool on) async {
    if (on) {
      final key = vault.exportKey();
      try {
        await secure.storeBiometricKey(base64.encode(key));
      } finally {
        zero(key);
      }
      dismissBiometricLost();
      store.kvSet('biometric', '1', notify: true);
    } else {
      await secure.clearBiometricKey();
      store.kvSet('biometric', null, notify: true);
    }
  }

  /// Is this the owner, now? For things an unlocked app alone must not
  /// allow. Unlike unlocking, neither check changes anything: not the lock,
  /// not the fingerprint setting.
  Future<bool> checkPassphrase(String passphrase) => vault.verify(keyslot!, passphrase);

  /// Shows the fingerprint prompt. True only if it released this vault's key.
  Future<bool> checkBiometrics() async {
    if (!biometricEnabled) return false;
    final ({BioRead state, String? key}) r;
    try {
      r = await orPromptClosed(secure.readBiometricKey());
    } on PromptClosed {
      return false;
    }
    if (r.state != BioRead.ok || !vault.isUnlocked) return false;
    final own = vault.exportKey();
    try {
      return base64.encode(own) == r.key;
    } finally {
      zero(own);
    }
  }

  /// Re-wraps the vault key; no record is re-encrypted.
  ///
  /// Works on a copy of the key, so the vault may lock before this is done,
  /// and saves the new keyslot only after opening it again: it is the only
  /// way back into the vault.
  Future<void> changePassphrase(String current, String next) async {
    final slot = keyslot!;
    final key = vault.exportKey();
    final own = Vault(crypto), check = Vault(crypto);
    try {
      own.unlockWithKey(key);
      if (!await own.verify(slot, current)) {
        throw const CryptoException('wrong passphrase');
      }
      final fresh = await own.changePassphrase(slot, next);
      await check.unlock(fresh, next);
      check.openLocal('new keyslot', own.sealLocal('new keyslot', utf8.encode('ok')));
      // Marked first: a keyslot that is changed but not marked would never
      // reach the other devices.
      SyncEngine.markKeyslotChanged(store);
      store.kvSet('keyslot', fresh.encode());
    } finally {
      zero(key);
      own.lock();
      check.lock();
    }
    unawaited(sync.syncNow());
  }

  /// Erases everything on this device.
  /// Erase this device: revokes it on the sync server (best effort), then
  /// removes everything the app stores here, as uninstalling would.
  Future<void> resetDevice() async {
    sessions.closeAll();
    if (sync.configured) await sync.disconnect();
    sync.onLock();
    vpn.turnOff();
    vault.lock();
    await secure.clearBiometricKey();
    await secure.write('sync_token', null);
    await secure.write('sync_token_pending', null);
    await secure.write('sync_key', null);
    store.wipe();
    pro.readVault(store);
    notifyListeners();
  }

  // ---------------------------------------------------------------- settings

  static const _synced = {'theme', 'term_theme', 'scrollback', 'keepalive'};
  static const _defaults = <String, Object>{
    'theme': 'dark',
    'term_theme': 'default',
    'scrollback': 5000,
    'keepalive': 30,
    'font_size': 14.0,
    'auto_lock_minutes': 15,
    'sync_interval': 60,
    'secure_everywhere': false,
    'volume_zoom': false,
    'update_check': true,
  };

  /// Synced settings are records (so they follow you); the rest are local.
  /// A local copy of synced settings lets the theme apply before unlock.
  T setting<T>(String key) {
    Object? v;
    if (_synced.contains(key) && vault.isUnlocked) {
      v = store.get(vault.deterministicId('setting|$key'))?.fields['value'];
    }
    v ??= store.kvJson('settings')[key];
    v ??= _defaults[key];
    if (T == double && v is num) return v.toDouble() as T;
    if (T == int && v is num) return v.toInt() as T;
    return v as T;
  }

  void setSetting(String key, Object value) {
    if (_synced.contains(key) && vault.isUnlocked) {
      store.put(RecordType.setting,
          id: vault.deterministicId('setting|$key'),
          {'key': key, 'value': value});
    }
    store.kvSetJson('settings', {...store.kvJson('settings'), key: value});
    if (key == 'sync_interval') sync.restart();
  }

  void _cacheSettings() {
    final cache = store.kvJson('settings');
    for (final k in _synced) {
      final v = store.get(vault.deterministicId('setting|$k'))?.fields['value'];
      if (v != null) cache[k] = v;
    }
    store.kvSetJson('settings', cache, notify: false);
  }

  // ---------------------------------------------------------------- data helpers

  List<Rec> get hosts => store.list(RecordType.host);
  List<Rec> get groups => store.list(RecordType.group)
    ..sort((a, b) => a.str('name').toLowerCase().compareTo(b.str('name').toLowerCase()));
  List<Rec> get credentials => store.list(RecordType.credential)
    ..sort((a, b) => a.str('label').toLowerCase().compareTo(b.str('label').toLowerCase()));
  List<Rec> get conflicts => store.list(RecordType.conflict)
    ..sort((a, b) => b.integer('created_at').compareTo(a.integer('created_at')));

  TerminalSession connect(Rec host) {
    vpn.userAsked();
    return sessions.openHost(host,
        defaultKeepalive: setting<int>('keepalive'), withForwards: pro.allows(ProFeature.forwards));
  }

  /// The login for a host that came from outside: one that asks for the
  /// password, as "Save this host" makes after a quick connect. A saved login
  /// with the same username is never picked: "root" on one server says
  /// nothing about "root" on another, and its password would be sent there.
  /// One that holds no secret can be shared. A new one gets [id], if given.
  String? _askingLogin(String? username, {String? id}) {
    final u = username?.trim();
    if (u == null || u.isEmpty) return null;
    final all = credentials;
    final have = all
        .where((c) =>
            c.str('username') == u &&
            c.flag('prompt_password') &&
            c.str('password').isEmpty &&
            c.str('private_key').isEmpty)
        .firstOrNull;
    if (have != null) return have.id;
    return store.put(RecordType.credential, id: id, {
      'label': all.any((c) => c.str('label') == u) ? '$u (asks for password)' : u,
      'username': u,
      'prompt_password': true,
    });
  }

  /// Saved logins with this name, however it is capitalised.
  List<Rec> loginsNamed(String name) {
    final n = name.trim().toLowerCase();
    return n.isEmpty ? const [] : credentials.where((c) => c.str('label').trim().toLowerCase() == n).toList();
  }

  /// Saves a suggested host in the vault, because the user asked for it, and
  /// takes it off the server's list. [login] is what the user agreed to on
  /// the same screen as the address. This never connects, and trusts no host
  /// key. Returns the new host's id.
  ///
  /// The ids come from the suggestion's, so adding it on two devices before
  /// they sync still makes one host.
  String addSuggestedHost(SuggestedHost s, SuggestedLogin login) {
    final id = vault.deterministicId('suggested-host|${s.id}');
    if (store.syncRow(id) == null) {
      store.put(RecordType.host, id: id, {
        'nickname': s.name,
        'hostname': s.hostname,
        'port': s.port,
        'credential_id': switch (login) {
          SavedLogin(:final id) => id,
          AskForPassword() => _askingLogin(s.username, id: vault.deterministicId('suggested-login|${s.id}')),
          NoLogin() => null,
        },
        'auth_order': AuthOrder.keyThenPassword,
        'group_id': null,
        'tags': <String>[],
        'notes': '',
      });
    }
    sync.settleSuggestion(s.id);
    return id;
  }

  /// The saved host with this address, if there is one.
  Rec? hostAt(String hostname, int port) => hosts
      .where((r) => _address(r.str('hostname'), r.integer('port', 22)) == _address(hostname, port))
      .firstOrNull;

  static String _address(String hostname, int port) => '${hostname.toLowerCase()}:$port';

  /// Whether a host with this address is already saved.
  bool hasHost(ImportedHost h) => hostAt(h.hostname, h.port) != null;

  /// Adds imported hosts, skipping ones already present (same hostname and
  /// port). Returns how many were added. [logins] says which saved login goes
  /// with an item, for a key imported along with it.
  int importHosts(List<ImportedHost> items, {Map<ImportedHost, String> logins = const {}}) {
    // Host ids by address, and what a jump host may be called.
    final byAddress = <String, String>{}, byName = <String, String>{};
    for (final h in hosts) {
      byAddress[_address(h.str('hostname'), h.integer('port', 22))] = h.id;
      byName[h.str('hostname').toLowerCase()] = h.id;
    }
    for (final h in hosts) {
      byName[h.str('nickname').toLowerCase()] = h.id;
    }
    final groupIds = {for (final g in groups) g.str('name').toLowerCase(): g.id};
    final fresh = <ImportedHost, String>{};
    for (final h in items) {
      final key = _address(h.hostname, h.port);
      final have = byAddress[key];
      if (have != null) {
        byName[h.nickname.toLowerCase()] = have;
        continue;
      }
      String? groupId;
      final g = h.group?.trim();
      if (g != null && g.isNotEmpty) {
        groupId = groupIds[g.toLowerCase()] ??=
            store.put(RecordType.group, {'name': g});
      }
      fresh[h] = byAddress[key] = byName[h.nickname.toLowerCase()] = store.put(RecordType.host, {
        'nickname': h.nickname,
        'hostname': h.hostname,
        'port': h.port,
        'credential_id': logins[h] ?? _askingLogin(h.user),
        'auth_order': AuthOrder.keyThenPassword,
        'group_id': groupId,
        'tags': h.tags,
        'notes': [
          if (h.identityFile != null) 'Key file: ${h.identityFile}',
        ].join('\n'),
      });
    }
    // Second pass: link jump hosts, also ones that were here before. One that
    // can't be found goes in the notes, so it isn't lost without a word.
    fresh.forEach((h, id) {
      final jump = h.proxyJump;
      if (jump == null || jump.isEmpty) return;
      final via = byName[jump.toLowerCase()];
      if (via != null && via != id) {
        store.update(id, {'jump_host_id': via});
      } else {
        final notes = store.get(id)!.str('notes');
        store.update(id, {
          'notes': [if (notes.isNotEmpty) notes, 'Jump host not found when imported: $jump'].join('\n')
        });
      }
    });
    return fresh.length;
  }
}

/// The login a suggested host gets when it is added.
sealed class SuggestedLogin {
  const SuggestedLogin();
}

/// One from the vault, by its id.
class SavedLogin extends SuggestedLogin {
  final String id;
  const SavedLogin(this.id);
}

/// The suggested username, with the password asked for on connecting.
class AskForPassword extends SuggestedLogin {
  const AskForPassword();
}

class NoLogin extends SuggestedLogin {
  const NoLogin();
}

/// Sync wiring: configuration, enrollment and the engine's lifetime.
class SyncService {
  final App app;
  SyncEngine? engine;
  SyncApi? api;
  DriveFiles? _drive;
  StreamSubscription<SyncStatus>? _sub;
  SyncService(this.app);

  Store get _store => app.store;

  /// Google sign-in for Drive sync, or null where this build can't offer it.
  late final DriveAuth? driveAuth = driveAuthForTests ?? DriveAuth.forPlatform(app.secure);

  /// Tests: a stand-in sync server.
  @visibleForTesting
  static http.Client Function()? serverClientForTests;

  /// A client for a sync server, through the home VPN where that is needed.
  http.Client _client(String? pin) => serverClientForTests != null
      ? serverClientForTests!()
      : HttpSyncApi.clientThrough(app.vpn.dialQuietly, pin: pin);

  /// Tests: a stand-in Google sign-in and HTTP client for Drive.
  @visibleForTesting
  static DriveAuth? driveAuthForTests;
  @visibleForTesting
  static http.Client Function()? driveClientForTests;

  DriveFiles _driveFiles(DriveAuth auth) => DriveFiles(auth.token, client: driveClientForTests?.call());
  bool get driveAvailable => driveAuth != null;

  Map<String, dynamic> get config => _store.kvJson('sync');
  bool get configured => config['url'] != null || isDrive;

  /// Syncing through the user's own Google Drive rather than a server.
  bool get isDrive => config['backend'] == 'drive';
  String? get url => config['url'] as String?;
  bool get insecureLan => config['allow_insecure'] == true;
  SyncStatus? get status => engine?.current;

  HttpSyncApi _api(String url, String token, String? pin,
          {String? pending, TokenSaver? save}) =>
      HttpSyncApi(url, token,
          client: _client(pin),
          pendingToken: pending,
          saveTokens: save);

  /// Saves the token and any unconfirmed new one from a rotation, so a
  /// rotation whose reply was lost can be finished after a restart.
  Future<void> _saveTokens(String token, String? pending) async {
    await app.secure.write('sync_token_pending', pending);
    await app.secure.write('sync_token', token);
  }

  /// Sync is SSH Sync Pro in the Play and Windows builds.
  bool get allowed => app.pro.allows(ProFeature.sync);

  /// Whether this device may be connected to a server or Drive. Windows may
  /// without Pro, because the shared vault is where it finds out that Pro
  /// was bought on the phone. Until then it doesn't sync: see [_look].
  bool get connectable => allowed || app.pro.fromPhone;

  /// Connected, but Pro hasn't shown up in the vault (or has ended).
  bool get waitingForPro => configured && !allowed && app.pro.fromPhone;

  Timer? _watch;
  Duration _interval = const Duration(seconds: 60);

  /// Syncs from now on, or without Pro only watches the vault for it.
  void _run(Duration interval) {
    _interval = interval;
    _watch?.cancel();
    _watch = null;
    if (allowed) {
      engine!.start(interval: interval);
    } else {
      engine!.stop();
      _watch = Timer.periodic(interval, (_) => _look());
      unawaited(_look());
    }
  }

  /// Reads what is new in the shared vault for word of Pro, and nothing else:
  /// no hosts come in and no changes go out.
  Future<bool> _look() async {
    final ok = await engine?.lookFor((r) => SharedPro.isRecord(r.type, r.fields)) ?? false;
    if (app.unlocked) app.pro.readVault(_store);
    return ok;
  }

  void _onStatus(SyncStatus s) {
    if (s.phase == SyncPhase.idle && app.unlocked) {
      // Another device's purchase, or its end, came in with this sync.
      app.pro.readVault(_store);
      unawaited(_readSuggestions());
    }
    app.touch();
  }

  // ---- suggested hosts ----

  List<SuggestedHost> _suggested = const [];

  /// Hosts on the server's waiting list that the user hasn't added or
  /// dismissed yet. Kept in memory only, and empty while the vault is locked.
  List<SuggestedHost> get suggestions {
    if (_suggested.isEmpty) return const [];
    final done = _settled;
    return [for (final s in _suggested) if (!done.contains(s.id)) s];
  }

  /// Added or dismissed here, and not yet seen to be gone from the server.
  Set<String> get _settled =>
      ((_store.kvJson('suggestions_settled')['ids'] as List?) ?? const []).cast<String>().toSet();
  void _setSettled(Set<String> ids) => ids.isEmpty
      ? _store.kvSet('suggestions_settled', null)
      : _store.kvSetJson('suggestions_settled', {'ids': ids.toList()}, notify: false);

  /// The user added or dismissed this one. It disappears here at once, also
  /// offline, and from the server now or with the next sync.
  void settleSuggestion(String id) {
    _setSettled({..._settled, id});
    app.touch();
    unawaited(_readSuggestions());
  }

  /// Finds out what the server calls this device, for one that was enrolled
  /// before the app kept that itself.
  Future<void> learnName() async {
    final a = api;
    if (a is! HttpSyncApi || _store.kvGet('device_name') != null) return;
    try {
      final me = (await a.devices()).where((d) => d.current).firstOrNull;
      if (me != null) _store.kvSet('device_name', me.name);
    } catch (_) {}
  }

  Future<void>? _reading;
  bool _readAgain = false;

  /// Reads the list, one read at a time. A call during a read makes it go
  /// round once more, so what was just settled is passed on.
  Future<void> _readSuggestions() {
    if (_reading != null) {
      _readAgain = true;
      return _reading!;
    }
    return _reading = () async {
      do {
        _readAgain = false;
        await _readSuggestionsOnce();
      } while (_readAgain);
    }()
        .whenComplete(() => _reading = null);
  }

  Future<void> _readSuggestionsOnce() async {
    final a = api;
    // Part of syncing with a server; Drive has no such list.
    if (a is! HttpSyncApi || !allowed) return;
    try {
      // Null: a server from before this feature.
      final list = await a.suggestedHosts() ?? const <SuggestedHost>[];
      if (!identical(api, a) || !app.unlocked) return;
      final listed = {for (final s in list) s.id};
      // An id is forgotten only once the server no longer lists it.
      final settled = _settled, still = settled.intersection(listed);
      if (still.length != settled.length) _setSettled(still);
      _suggested = list;
      app.touch();
      for (final id in still) {
        await a.settleSuggestion(id);
      }
    } catch (_) {
      // Never in the way of syncing; the next sync tries again.
    }
  }

  Future<void>? _starting;

  /// Starts the engine if sync is set up. Calls that overlap share one start,
  /// so two callers can't start two engines.
  Future<void> onUnlock() => _starting ??= _onUnlock().whenComplete(() => _starting = null);

  Future<void> _onUnlock() async {
    if (!configured || engine != null || !connectable) return;
    if (isDrive) return _startDrive();
    final token = await app.secure.read('sync_token');
    final pending = await app.secure.read('sync_token_pending');
    final sk = await app.secure.read('sync_key');
    if (token == null || !app.unlocked) return;
    api = _api(url!, token, config['cert_pin'] as String?,
        pending: pending, save: _saveTokens);
    engine = SyncEngine(_store, api!,
        syncKey: sk == null ? null : SyncKey.parse(sk));
    _sub = engine!.status.listen(_onStatus);
    _run(Duration(seconds: app.setting<int>('sync_interval')));
  }

  Future<void> _startDrive() async {
    final auth = driveAuth;
    final id = config['device_id'] as String?;
    final sk = await app.secure.read('sync_key');
    if (auth == null || id == null || sk == null || !app.unlocked) return;
    _drive = _driveFiles(auth);
    api = _cloud(_drive!, id, SyncKey.parse(sk));
    engine = SyncEngine(_store, api!, syncKey: SyncKey.parse(sk));
    _sub = engine!.status.listen(_onStatus);
    // Every run lists the folder; Drive's free quota is generous, but there
    // is no need to look more than every two minutes.
    final s = app.setting<int>('sync_interval');
    _run(Duration(seconds: s < 120 ? 120 : s));
  }

  CloudSyncApi _cloud(CloudFiles files, String deviceId, Uint8List? sk) =>
      CloudSyncApi(files, deviceId, app.vault,
          syncKey: sk,
          deviceName: config['device_name'] as String? ?? '',
          platform: _platform);

  void onLock() {
    _watch?.cancel();
    _watch = null;
    _sub?.cancel();
    engine?.dispose();
    final a = api;
    if (a is HttpSyncApi) a.close();
    _drive?.close();
    engine = null;
    api = null;
    _drive = null;
    _suggested = const [];
  }

  /// Pro turned on or off: start or stop the engine to match.
  void onEntitlementChanged() {
    if (engine != null && connectable) {
      _run(_interval);
    } else if (allowed) {
      onUnlock();
    } else {
      unawaited(_lastSync());
    }
    app.touch();
  }

  /// Pro ended on this phone: one more sync, so the vault's other devices
  /// hear about it, then stop.
  Future<void> _lastSync() async {
    try {
      await engine?.syncOnce().timeout(const Duration(seconds: 15));
    } catch (_) {}
    if (!allowed) onLock();
    app.touch();
  }

  void restart() {
    if (engine == null) return;
    onLock();
    onUnlock();
  }

  Future<bool> syncNow() async {
    if (!allowed) {
      final ok = await _look();
      if (!allowed) return ok;
    }
    return await engine?.syncOnce() ?? false;
  }

  /// The first device in an empty server or Drive puts its vault there even
  /// while it waits for Pro, or the phone would have nothing to join.
  Future<void> _firstUpload() async {
    if (!allowed) await engine?.syncOnce();
  }

  /// Android blocks plain HTTP for apps without a cleartext config, so the
  /// insecure LAN option exists only on desktop.
  String? checkUrl(String url, bool allowInsecure) =>
      UrlPolicy.check(url, allowInsecureLan: allowInsecure && !Platform.isAndroid);

  String get _platform =>
      Platform.isAndroid ? 'android' : Platform.isWindows ? 'windows' : Platform.isLinux ? 'linux' : 'other';

  Future<void> _save(String url, EnrollResult e, String skText,
      {required bool allowInsecure, String? pin}) async {
    await app.secure.write('sync_token', e.token);
    await app.secure.write('sync_token_pending', null);
    await app.secure.write('sync_key', skText);
    _store.resetSyncState();
    _store.kvSet('sync_cursor', null);
    _store.kvSet('keyslot_version', null);
    _store.kvSetJson('sync', {
      'url': url.trim().replaceAll(RegExp(r'/+$'), ''),
      'device_id': e.deviceId,
      'vault_id': e.vaultId,
      'allow_insecure': allowInsecure,
      'cert_pin': pin,
    });
  }

  /// Ask the server to send a one-time code to its owner's Telegram.
  Future<void> requestCode(String url, String deviceName,
      {bool allowInsecure = false, String? pin}) async {
    final problem = checkUrl(url, allowInsecure);
    if (problem != null) throw StateError(problem);
    final client = _client(pin);
    try {
      await HttpSyncApi.requestEnrollmentCode(url, deviceName, _platform, client: client);
    } finally {
      client.close();
    }
  }

  /// Connect this (unlocked) device to a server. If the server already holds
  /// a vault, [syncKeyText] is required and must open it.
  Future<void> enroll(String url, String code, String deviceName,
      {String? syncKeyText, bool allowInsecure = false, String? pin}) async {
    final problem = checkUrl(url, allowInsecure);
    if (problem != null) throw StateError(problem);
    final client = _client(pin);
    final e = await HttpSyncApi.enroll(url, code, deviceName, _platform, client: client);
    final probe = _api(url, e.token, pin);
    var first = false;
    try {
      final remote = await probe.getKeyslot();
      final String skText;
      if (remote == null) {
        first = true;
        skText = SyncKey.format(SyncKey.generate(app.crypto));
      } else {
        if (syncKeyText == null || syncKeyText.trim().isEmpty) {
          throw StateError('This server already has a vault. Enter its sync key.');
        }
        final Keyslot theirs;
        try {
          theirs = SyncKey.openKeyslot(app.crypto, SyncKey.parse(syncKeyText), remote.blob);
        } on Exception {
          throw StateError('That sync key does not match this server.');
        }
        if (theirs.vaultId != app.keyslot!.vaultId) {
          throw StateError('The server holds a different vault than this device. '
              'To join it, reset this device and choose "Join existing vault".');
        }
        skText = SyncKey.format(SyncKey.parse(syncKeyText));
      }
      await _save(url, e, skText, allowInsecure: allowInsecure, pin: pin);
      _store.kvSet('device_name', deviceName);
    } catch (_) {
      // Do not leave a half-enrolled device on the server.
      try {
        await probe.revokeDevice(e.deviceId);
      } catch (_) {}
      rethrow;
    } finally {
      probe.close();
    }
    await onUnlock();
    if (first) await _firstUpload();
    await syncNow();
  }

  /// A join whose enrollment worked but whose passphrase or sync key was
  /// wrong. The enrollment code is used up by then, so the device stays
  /// enrolled and the next try with the same server and code reuses it
  /// instead of asking for a new code. [abandonJoin] removes it.
  _PendingJoin? _pendingJoin;

  /// First run on a new device: fetch the vault from the server, then unlock
  /// it with the master passphrase.
  Future<void> joinExisting(String url, String code, String syncKeyText,
      String passphrase, String deviceName,
      {bool allowInsecure = false, String? pin}) async {
    final problem = checkUrl(url, allowInsecure);
    if (problem != null) throw StateError(problem);
    final sk = SyncKey.parse(syncKeyText);
    final key = _PendingJoin.keyFor(url, code, pin);
    final pending = _pendingJoin;
    final EnrollResult e;
    if (pending != null && pending.key == key) {
      e = pending.enrollment;
    } else {
      await abandonJoin();
      final client = _client(pin);
      e = await HttpSyncApi.enroll(url, code, deviceName, _platform, client: client);
    }
    final probe = _api(url, e.token, pin);
    var keepEnrollment = false;
    try {
      final remote = await probe.getKeyslot();
      if (remote == null) {
        throw StateError('This server has no vault yet. Create a vault on this '
            'device first, then connect it under Sync.');
      }
      final Keyslot slot;
      try {
        slot = SyncKey.openKeyslot(app.crypto, sk, remote.blob);
      } on CryptoException {
        keepEnrollment = true;
        throw StateError('That sync key does not match this server.');
      }
      try {
        await app.vault.unlock(slot, passphrase);
      } on CryptoException {
        keepEnrollment = true;
        rethrow;
      }
      _store.kvSet('keyslot', slot.encode());
      await _save(url, e, SyncKey.format(sk), allowInsecure: allowInsecure, pin: pin);
      _store.kvSet('keyslot_version', '${remote.version}');
      _pendingJoin = null;
    } catch (_) {
      if (keepEnrollment) {
        // Typing the passphrase or sync key again must not need a new code.
        _pendingJoin = _PendingJoin(key, url, pin, e);
      } else {
        _pendingJoin = null;
        try {
          await probe.revokeDevice(e.deviceId);
        } catch (_) {}
      }
      rethrow;
    } finally {
      probe.close();
    }
    app._afterUnlock();
    // _afterUnlock starts the engine without waiting; wait for it here so
    // the first sync runs now.
    await onUnlock();
    await syncNow();
  }

  /// Gives up a join left waiting by a wrong passphrase or sync key, so the
  /// half-enrolled device does not stay on the server.
  Future<void> abandonJoin() async {
    final p = _pendingJoin;
    _pendingJoin = null;
    if (p == null) return;
    final api = _api(p.url, p.enrollment.token, p.pin);
    try {
      await api.revokeDevice(p.enrollment.deviceId);
    } catch (_) {
    } finally {
      api.close();
    }
  }

  // ---- Google Drive ----

  static String _newDeviceId() {
    final r = Random.secure();
    return List.generate(16, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  }

  static String _trimName(String name) {
    final n = name.trim();
    return n.length > 64 ? n.substring(0, 64) : n;
  }

  DriveAuth _auth() {
    final a = driveAuth;
    if (a == null) throw StateError('Google Drive sync is not available in this build.');
    return a;
  }

  Future<void> _saveDrive(String deviceId, String vaultId, String skText, String deviceName) async {
    await app.secure.write('sync_token', null);
    await app.secure.write('sync_token_pending', null);
    await app.secure.write('sync_key', skText);
    _store.resetSyncState();
    _store.kvSet('sync_cursor', null);
    _store.kvSet('keyslot_version', null);
    _store.kvSetJson('sync', {
      'backend': 'drive',
      'device_id': deviceId,
      'vault_id': vaultId,
      'device_name': deviceName,
    });
  }

  /// Sync this (unlocked) device through the user's Google Drive. Asks the
  /// user to pick a Google account. If that Drive already holds a vault,
  /// [syncKeyText] is required and must open it, and it must be this
  /// device's vault.
  Future<void> connectDrive(String deviceName, {String? syncKeyText}) async {
    if (configured) throw StateError('Disconnect the current sync first.');
    final auth = _auth();
    await auth.signIn();
    final files = _driveFiles(auth);
    var first = false;
    try {
      // No sync key yet: this only asks whether any keyslot is there.
      final remote = await _cloud(files, _newDeviceId(), null).getKeyslot();
      final String skText;
      if (remote == null) {
        first = true;
        skText = SyncKey.format(SyncKey.generate(app.crypto));
      } else {
        if (syncKeyText == null || syncKeyText.trim().isEmpty) {
          throw StateError('This Google Drive already has an SSH Sync vault. '
              'Enter its sync key (Sync > Add device on your other device).');
        }
        final sk = SyncKey.parse(syncKeyText);
        final real = await _cloud(files, _newDeviceId(), sk).getKeyslot();
        if (real == null) {
          throw StateError('That sync key does not match the vault in this Google Drive.');
        }
        final theirs = SyncKey.openKeyslot(app.crypto, sk, real.blob);
        if (theirs.vaultId != app.keyslot!.vaultId) {
          throw StateError('This Google Drive holds a different vault than this device. '
              'To join it, reset this device and choose "Join existing vault".');
        }
        skText = SyncKey.format(sk);
      }
      await _saveDrive(_newDeviceId(), app.keyslot!.vaultId, skText, _trimName(deviceName));
    } catch (_) {
      await auth.signOut();
      rethrow;
    } finally {
      files.close();
    }
    await onUnlock();
    if (first) await _firstUpload();
    await syncNow();
  }

  /// First run on a new device: fetch the vault from Google Drive, then
  /// unlock it with the master passphrase.
  Future<void> joinDrive(String syncKeyText, String passphrase, String deviceName) async {
    final sk = SyncKey.parse(syncKeyText);
    final auth = _auth();
    await auth.signIn();
    final files = _driveFiles(auth);
    final id = _newDeviceId();
    try {
      final remote = await _cloud(files, id, sk).getKeyslot();
      if (remote == null) {
        throw StateError('No vault for this sync key was found in this Google Drive. '
            'Sign in with the same Google account as your other device, and check the sync key.');
      }
      final slot = SyncKey.openKeyslot(app.crypto, sk, remote.blob);
      await app.vault.unlock(slot, passphrase);
      _store.kvSet('keyslot', slot.encode());
      await _saveDrive(id, slot.vaultId, SyncKey.format(sk), _trimName(deviceName));
      _store.kvSet('keyslot_version', '${remote.version}');
    } catch (_) {
      await auth.signOut();
      rethrow;
    } finally {
      files.close();
    }
    app._afterUnlock();
    // _afterUnlock starts the engine without waiting; wait for it here so
    // the first sync runs now.
    await onUnlock();
    await syncNow();
  }

  /// Sign in to Google again after the grant expired or was removed.
  Future<void> signInToDriveAgain() async {
    await _auth().signIn();
    restart();
    await syncNow();
  }

  /// Remove another device. On Drive, this device then uploads its whole
  /// copy again, so whatever the removed device wrote earlier (and this
  /// device has) stays available to the rest.
  Future<void> removeDevice(String id) async {
    await api!.revokeDevice(id);
    if (isDrive) {
      _store.resetSyncState();
      await syncNow();
    }
  }

  /// After the Drive copy was deleted (outside the app, or from another
  /// device): upload everything this device has, as a fresh start.
  Future<void> uploadAgain() async {
    _store.resetSyncState();
    _store.kvSet('sync_cursor', null);
    _store.kvSet('keyslot_version', null);
    restart();
    await _firstUpload();
    await syncNow();
  }

  /// Delete every SSH Sync file in the user's Google Drive and stop syncing
  /// here. Local data stays. Other devices stop syncing until they upload
  /// again or disconnect.
  Future<int> deleteDriveData() async {
    if (!isDrive) throw StateError('Not syncing with Google Drive.');
    final a = api;
    final int n;
    if (a is CloudSyncApi) {
      n = await a.deleteEverything();
    } else {
      // Sync isn't running (locked, or Pro lapsed): delete all the same.
      final files = _driveFiles(_auth());
      try {
        n = await _cloud(files, config['device_id'] as String, null).deleteEverything();
      } finally {
        files.close();
      }
    }
    await disconnect(revokeSelf: false);
    return n;
  }

  /// Stop syncing on this device. Local data stays.
  Future<void> disconnect({bool revokeSelf = true}) async {
    final id = config['device_id'] as String?;
    if (revokeSelf && id != null) {
      // On a server, revoke even when sync isn't running (locked, or Pro
      // lapsed). Don't let an unreachable server or Drive hold up leaving.
      SyncApi? revoker = api;
      HttpSyncApi? temp;
      final token = revoker == null && !isDrive && url != null ? await app.secure.read('sync_token') : null;
      if (token != null) revoker = temp = _api(url!, token, config['cert_pin'] as String?);
      try {
        await revoker?.revokeDevice(id).timeout(const Duration(seconds: 8));
      } catch (_) {}
      temp?.close();
    }
    final wasDrive = isDrive;
    onLock();
    if (wasDrive) await driveAuth?.signOut();
    await app.secure.write('sync_token', null);
    await app.secure.write('sync_token_pending', null);
    await app.secure.write('sync_key', null);
    _store.kvSet('sync', null);
    _store.kvSet('sync_cursor', null);
    _store.kvSet('sync_last_success', null);
    _store.kvSet('keyslot_version', null);
    _store.resetSyncState();
  }

  /// Text for the QR another device scans to join: server address, a
  /// one-time code and the sync key. Treat it like a password.
  Future<({String payload, String code, int expiresAt, String syncKey})> invite() async {
    final sk = (await app.secure.read('sync_key'))!;
    if (isDrive) {
      // No code: the other device signs in to the same Google account, and
      // the sync key is what lets it open the vault.
      return (
        payload: jsonEncode({'sshsync': 1, 'drive': true, 'sk': sk}),
        code: '',
        expiresAt: 0,
        syncKey: sk,
      );
    }
    final c = await api!.createEnrollmentCode();
    return (
      payload: jsonEncode({
        'sshsync': 1,
        'url': url,
        'code': c.code,
        'sk': sk,
        if (config['cert_pin'] != null) 'pin': config['cert_pin'],
        if (insecureLan) 'insecure': true,
      }),
      code: c.code,
      expiresAt: c.expiresAt,
      syncKey: sk,
    );
  }

  static Map<String, dynamic>? parseInvite(String text) {
    try {
      final j = jsonDecode(text) as Map<String, dynamic>;
      return j['sshsync'] == 1 ? j : null;
    } catch (_) {
      return null;
    }
  }
}

class _PendingJoin {
  final String key, url;
  final String? pin;
  final EnrollResult enrollment;
  _PendingJoin(this.key, this.url, this.pin, this.enrollment);

  static String keyFor(String url, String code, String? pin) =>
      '${url.trim().toLowerCase()}|${code.trim().toUpperCase()}|${(pin ?? '').trim().toLowerCase()}';
}
