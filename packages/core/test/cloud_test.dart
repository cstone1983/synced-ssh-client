import 'dart:convert';
import 'dart:typed_data';

import 'package:sshsync_core/sshsync_core.dart';
import 'package:test/test.dart';

import 'fake_drive.dart';

class Device {
  final String id;
  final Store store;
  final CloudSyncApi api;
  final SyncEngine engine;
  Device(this.id, this.store, this.api, this.engine);
  Future<bool> sync() => engine.syncOnce();
}

void main() {
  late SodiumCrypto c;
  late FakeDrive drive;
  late Vault first;
  late Keyslot slot;
  late Uint8List sk;
  var clock = 1000000;

  setUpAll(() async => c = await SodiumCrypto.load());

  setUp(() async {
    drive = FakeDrive();
    first = Vault(c);
    slot = await first.create('passphrase', params: KdfParams.fast);
    sk = SyncKey.generate(c);
  });

  DriveFiles files() => DriveFiles(({refresh = false}) async => 'good', client: drive.client());

  /// A device of the same vault, signed in to the same Google account.
  Device device(String id, {int compactAfter = 40, int readBudget = 25, Uint8List? syncKey}) {
    final v = Vault(c)..unlockWithKey(first.exportKey());
    final s = Store.memory(v, now: () => clock += 10);
    s.kvSet('keyslot', slot.encode());
    final api = CloudSyncApi(files(), id, v,
        syncKey: syncKey ?? sk,
        deviceName: 'Phone $id',
        platform: 'android',
        compactAfter: compactAfter,
        readBudget: readBudget);
    return Device(id, s, api, SyncEngine(s, api, syncKey: syncKey ?? sk));
  }

  test('a host added on A appears on B, through Drive', () async {
    final a = device('a'), b = device('b');
    final id = a.store.put('host', {'nickname': 'pve', 'hostname': '10.0.0.2', 'port': 22});
    expect(await a.sync(), isTrue);
    expect(a.store.pendingCount, 0);
    expect(await b.sync(), isTrue);
    expect(b.store.get(id)!.fields, {'nickname': 'pve', 'hostname': '10.0.0.2', 'port': 22});
    expect(b.store.pendingCount, 0);

    // And back again.
    b.store.update(id, {'port': 2222});
    await b.sync();
    await a.sync();
    expect(a.store.get(id)!.integer('port'), 2222);
    expect(a.store.pendingCount, 0);
  });

  test('offline edits: different fields merge, the same field becomes a conflict', () async {
    final a = device('a'), b = device('b');
    final id = a.store.put('host', {'nickname': 'pve', 'hostname': '10.0.0.2', 'port': 22, 'notes': ''});
    await a.sync();
    await b.sync();

    drive.offline = true;
    a.store.update(id, {'nickname': 'proxmox', 'port': 2222});
    b.store.update(id, {'nickname': 'hypervisor', 'notes': 'rack 1'});
    expect(await a.sync(), isFalse);
    expect(a.engine.current.phase, SyncPhase.offline);

    drive.offline = false;
    await a.sync();
    await b.sync();
    await a.sync();
    for (final d in [a, b]) {
      final h = d.store.get(id)!;
      expect(h.integer('port'), 2222);
      expect(h.str('notes'), 'rack 1');
      expect(h.str('nickname'), 'hypervisor', reason: 'later write wins');
      expect(d.store.list('conflict'), hasLength(1));
      expect(d.store.pendingCount, 0);
    }
  });

  test('deletes reach the other device', () async {
    final a = device('a'), b = device('b');
    final id = a.store.put('host', {'nickname': 'gone-soon'});
    await a.sync();
    await b.sync();
    a.store.delete(id);
    await a.sync();
    await b.sync();
    expect(b.store.get(id), isNull);
  });

  test('Drive only ever holds ciphertext: hosts, secrets and device names', () async {
    final a = device('a');
    const needles = ['pve-secret-host', '10.9.8.7', 'rootuser', 'hunter2!', 'PRIVATE-KEY-BODY', 'Phone a', 'android', 'salt'];
    final cred = a.store.put('credential', {
      'label': 'main', 'username': 'rootuser', 'password': 'hunter2!',
      'private_key': 'PRIVATE-KEY-BODY'
    });
    a.store.put('host', {'nickname': 'pve-secret-host', 'hostname': '10.9.8.7', 'credential_id': cred});
    expect(await a.sync(), isTrue);
    expect(drive.names(), contains('dev.a'));
    expect(drive.names(), contains('keyslot.a'));
    final everything = [
      drive.dump(),
      for (final f in drive.files.values) base64.encode(f.data),
    ].join('\n');
    for (final n in needles) {
      expect(everything.contains(n), isFalse, reason: n);
    }
    // The devices list still shows the name, to devices with the key.
    final list = await a.api.devices();
    expect(list.single.name, 'Phone a');
    expect(list.single.platform, 'android');
    expect(list.single.current, isTrue);
  });

  test('someone with only the Google account cannot plant data, a keyslot or a removal', () async {
    final a = device('a'), b = device('b');
    final id = a.store.put('host', {'nickname': 'real'});
    await a.sync();
    await b.sync();

    // An attacker writes straight into the folder with a valid Google token
    // but without the vault key or the sync key.
    final evil = files();
    final otherVault = Vault(c)..unlockWithKey(c.randomBytes(32));
    final otherSlot = await Vault(c).create('attacker', params: KdfParams.fast);
    await evil.create(CloudSyncApi.logName('evil', 1), Uint8List.fromList(utf8.encode(jsonEncode({
      'v': 1,
      'changes': [
        {'id': id, 'del': false, 'b': base64.encode(otherVault.sealSync(id, utf8.encode('{"nickname":"pwned"}')))},
        {'id': id, 'del': true, 'b': base64.encode(Uint8List(40))},
      ]
    }))));
    await evil.create(CloudSyncApi.logName('evil', 2), Uint8List.fromList(utf8.encode('not json')));
    await evil.create('keyslot.evil', SyncKey.sealKeyslot(c, SyncKey.generate(c), otherSlot),
        props: {'ver': '99999999999999'});
    await evil.create('rm.a', otherVault.sealSync('drive-remove|a', utf8.encode('{}')));
    await evil.create('dev.evil', otherVault.sealSync('drive-device|evil', utf8.encode('{"name":"Evil"}')));

    expect(await b.sync(), isTrue);
    expect(b.store.get(id)!.str('nickname'), 'real');
    expect(b.engine.current.unreadable, 3, reason: 'two forged changes and one junk file, counted');
    expect(await a.sync(), isTrue, reason: 'a forged removal is ignored');
    expect(a.engine.current.phase, SyncPhase.idle);

    // The planted keyslot is skipped: a joining device finds the real one.
    final ks = await b.api.getKeyslot();
    expect(SyncKey.openKeyslot(c, sk, ks!.blob).vaultId, slot.vaultId);
    final names = [for (final d in await a.api.devices()) d.name];
    expect(names, unorderedEquals(['Phone a', 'Phone b']));
    expect((await a.api.devices()).any((d) => d.revoked), isFalse);
  });

  test('removing a device from another one stops it, and others stop reading it', () async {
    final a = device('a'), b = device('b');
    await a.sync();
    final id = b.store.put('host', {'nickname': 'from-b'});
    await b.sync();
    await a.sync();
    await a.api.revokeDevice('b');
    expect((await a.api.devices()).firstWhere((d) => d.id == 'b').revoked, isTrue);

    b.store.put('host', {'nickname': 'after-removal'});
    expect(await b.sync(), isFalse);
    expect(b.engine.current.phase, SyncPhase.revoked);
    expect(b.store.list('host'), hasLength(2), reason: 'local data untouched');

    // The app re-uploads the remover's copy, so what the removed device had
    // already shared isn't lost when its files stop being read.
    a.store.resetSyncState();
    await a.sync();
    final c2 = device('c');
    await c2.sync();
    expect(c2.store.get(id)!.str('nickname'), 'from-b');
    expect([for (final h in c2.store.list('host')) h.str('nickname')], isNot(contains('after-removal')),
        reason: 'a removed device is not read');
  });

  test('own logs fold into a snapshot; a new device still gets everything', () async {
    final a = device('a', compactAfter: 5);
    final ids = <String>[];
    for (var i = 0; i < 12; i++) {
      ids.add(a.store.put('host', {'nickname': 'h$i'}));
      expect(await a.sync(), isTrue);
    }
    a.store.update(ids.first, {'nickname': 'renamed'});
    await a.sync();
    final logs = drive.names().where((n) => n.startsWith('log.a.')).length;
    expect(logs, lessThanOrEqualTo(5));
    expect(drive.names().where((n) => n.startsWith('snap.a.')), hasLength(1));

    final b = device('b', readBudget: 3);
    expect(await b.sync(), isTrue);
    expect(b.store.list('host'), hasLength(12));
    expect(b.store.get(ids.first)!.str('nickname'), 'renamed');
  });

  test('a reader part-way through catches up after the writer compacts', () async {
    final a = device('a', compactAfter: 4), b = device('b');
    for (var i = 0; i < 3; i++) {
      a.store.put('host', {'nickname': 'early$i'});
      await a.sync();
    }
    await b.sync();
    for (var i = 0; i < 6; i++) {
      a.store.put('host', {'nickname': 'late$i'});
      await a.sync();
    }
    await b.sync();
    expect(b.store.list('host'), hasLength(9));
  });

  test('passphrase change reaches the other device; the old keyslot is removed', () async {
    final a = device('a'), b = device('b');
    await a.sync();
    await b.sync();
    final slot2 = await a.store.vault.changePassphrase(slot, 'new passphrase', params: KdfParams.fast);
    a.store.kvSet('keyslot', slot2.encode());
    SyncEngine.markKeyslotChanged(a.store);
    expect(await a.sync(), isTrue);
    expect(drive.names().where((n) => n.startsWith('keyslot.')), ['keyslot.a']);
    await b.sync();
    final onB = Keyslot.decode(b.store.kvGet('keyslot')!);
    expect(await Vault(c).verify(onB, 'new passphrase'), isTrue);

    // B changes it back; A's file is replaced by B's.
    final slot3 = await b.store.vault.changePassphrase(onB, 'third', params: KdfParams.fast);
    b.store.kvSet('keyslot', slot3.encode());
    SyncEngine.markKeyslotChanged(b.store);
    expect(await b.sync(), isTrue);
    expect(drive.names().where((n) => n.startsWith('keyslot.')), ['keyslot.b']);
    await a.sync();
    expect(await Vault(c).verify(Keyslot.decode(a.store.kvGet('keyslot')!), 'third'), isTrue);
  });

  test('a wiped folder is reported, and uploading again restores it', () async {
    final a = device('a'), b = device('b');
    final id = a.store.put('host', {'nickname': 'keep-me'});
    await a.sync();
    await b.sync();
    await a.api.deleteEverything();
    expect(drive.files, isEmpty);

    expect(await a.sync(), isFalse);
    expect(a.engine.current.error, contains('deleted'));
    expect(a.engine.current.errorCode, 'cloud_reset');
    expect(a.store.get(id), isNotNull, reason: 'nothing local is lost');

    // "Upload again": forget what was synced and start over.
    a.store.resetSyncState();
    a.store.kvSet('sync_cursor', null);
    expect(await a.sync(), isTrue);
    final fresh = device('c');
    await fresh.sync();
    expect(fresh.store.get(id)!.str('nickname'), 'keep-me');
  });

  test('Drive REST: refreshes a refused token, pages the listing, maps errors', () async {
    var refreshed = 0;
    final f = DriveFiles(({refresh = false}) async {
      if (refresh) refreshed++;
      return refresh ? 'good' : 'stale';
    }, client: drive.client());
    await f.create('a.1', Uint8List.fromList([1, 2, 3]), props: {'ver': '5'});
    expect(refreshed, 1);

    drive.pageSize = 2;
    for (var i = 0; i < 4; i++) {
      await files().create('x.$i', Uint8List(0));
    }
    final all = await files().list();
    expect(all, hasLength(5));
    expect(all.firstWhere((x) => x.name == 'a.1').props['ver'], '5');
    expect(await files().read(all.firstWhere((x) => x.name == 'a.1').id), [1, 2, 3]);

    final updated = await files().update(all.first.id, Uint8List.fromList([9]), props: {'ver': '6'});
    expect(updated.props['ver'], '6');
    expect(await files().read(updated.id), [9]);

    await expectLater(files().read('missing'), throwsA(isA<CloudNotFound>()));
    drive.failNext = 1;
    await expectLater(files().list(), throwsA(isA<OfflineException>()));
    drive.offline = true;
    await expectLater(files().list(), throwsA(isA<OfflineException>()));
    drive.offline = false;
    drive.tokens.clear();
    await expectLater(files().list(), throwsA(isA<ApiException>()));
  });

  test('no pairing codes or tokens on Drive', () async {
    final a = device('a');
    expect(await a.api.rotateToken(), '');
    await expectLater(a.api.createEnrollmentCode(), throwsA(isA<ApiException>()));
  });
}
