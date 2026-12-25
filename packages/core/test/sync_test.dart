import 'dart:convert';
import 'dart:typed_data';

import 'package:sshsync_core/sshsync_core.dart';
import 'package:test/test.dart';

import 'fake_server.dart';

class Device {
  final Store store;
  final SyncEngine engine;
  Device(this.store, this.engine);
  Future<bool> sync() => engine.syncOnce();
}

void main() {
  late SodiumCrypto c;
  late FakeServer server;
  late Vault first;
  late Keyslot slot;
  var clock = 1000000;

  setUpAll(() async => c = await SodiumCrypto.load());

  /// A device sharing the same vault key, as after enrollment.
  Device device(String name, {bool withSyncKey = false}) {
    final v = Vault(c)..unlockWithKey(first.exportKey());
    final s = Store.memory(v, now: () => clock += 10);
    s.kvSet('keyslot', slot.encode());
    return Device(s, SyncEngine(s, server.client(name)));
  }

  setUp(() async {
    server = FakeServer();
    first = Vault(c);
    slot = await first.create('passphrase', params: KdfParams.fast);
  });

  test('(a) host added on A appears on B', () async {
    final a = device('a'), b = device('b');
    final id = a.store.put('host', {'nickname': 'pve', 'hostname': '10.0.0.2', 'port': 22});
    expect(a.store.pendingCount, 1);
    expect(await a.sync(), isTrue);
    expect(a.store.pendingCount, 0);
    expect(await b.sync(), isTrue);
    expect(b.store.get(id)!.fields, {'nickname': 'pve', 'hostname': '10.0.0.2', 'port': 22});
    expect(b.store.pendingCount, 0);
  });

  test('(b) offline edits: different fields merge, same field conflicts', () async {
    final a = device('a'), b = device('b');
    final id = a.store.put('host', {'nickname': 'pve', 'hostname': '10.0.0.2', 'port': 22, 'notes': ''});
    await a.sync();
    await b.sync();

    server.offline = true;
    a.store.update(id, {'nickname': 'proxmox', 'port': 2222});
    b.store.update(id, {'nickname': 'hypervisor', 'notes': 'rack 1'});
    expect(await a.sync(), isFalse);
    expect(a.engine.current.phase, SyncPhase.offline);
    expect(a.store.get(id)!.str('nickname'), 'proxmox', reason: 'usable offline');

    server.offline = false;
    await a.sync();
    await b.sync();
    await a.sync();

    for (final d in [a, b]) {
      final h = d.store.get(id)!;
      expect(h.integer('port'), 2222);
      expect(h.str('notes'), 'rack 1');
      expect(h.str('nickname'), 'hypervisor', reason: 'later write wins');
      final conflicts = d.store.list('conflict');
      expect(conflicts, hasLength(1), reason: 'surfaced on both devices');
      expect(conflicts.single.str('field'), 'nickname');
      expect(conflicts.single.fields['losing_value'], 'proxmox');
      expect(conflicts.single.fields['winning_value'], 'hypervisor');
      expect(d.store.pendingCount, 0);
    }

    // Resolving on A ("use the other value") reaches B.
    final conflict = a.store.list('conflict').single;
    a.store.update(id, {'nickname': conflict.fields['losing_value']});
    a.store.delete(conflict.id);
    await a.sync();
    await b.sync();
    expect(b.store.get(id)!.str('nickname'), 'proxmox');
    expect(b.store.list('conflict'), isEmpty);
  });

  test('(c) delete on A removes on B and erases content', () async {
    final a = device('a'), b = device('b');
    final id = a.store.put('credential', {'label': 'root', 'username': 'root', 'password': 'hunter2'});
    await a.sync();
    await b.sync();
    expect(b.store.get(id)!.str('password'), 'hunter2');
    a.store.delete(id);
    await a.sync();
    await b.sync();
    expect(b.store.get(id), isNull);
    expect(b.store.list('credential'), isEmpty);
    final row = b.store.db.select('SELECT data, secret FROM records WHERE id=?', [id]).first;
    expect(row['data'], '{}');
    expect(row['secret'], isNull);
  });

  test('(d) server never holds plaintext; local secrets are encrypted at rest', () async {
    final a = device('a');
    const needles = ['pve-secret-host', '10.9.8.7', 'rootuser', 'hunter2!', 'PRIVATE-KEY-BODY', 'homelab-tag'];
    final cred = a.store.put('credential', {
      'label': 'main', 'username': 'rootuser', 'password': 'hunter2!',
      'private_key': '-----BEGIN OPENSSH PRIVATE KEY-----\nPRIVATE-KEY-BODY\n-----END OPENSSH PRIVATE KEY-----'
    });
    a.store.put('host', {'nickname': 'pve-secret-host', 'hostname': '10.9.8.7', 'credential_id': cred, 'tags': ['homelab-tag']});
    a.store.put('known_host', {'host': '10.9.8.7', 'port': 22, 'fingerprint': 'SHA256:abc'},
        id: a.store.vault.deterministicId('known_host|10.9.8.7|22|ssh-ed25519'));
    await a.sync();
    expect(server.records, hasLength(3));
    final haystack = [
      ...server.allBlobs.map((b) => latin1.decode(b)),
      ...server.allBlobs.map(base64.encode),
      server.records.keys.join(' ')
    ].join('\n');
    for (final n in needles) {
      expect(haystack.contains(n), isFalse, reason: n);
    }
    expect(haystack.contains('host'), isFalse, reason: 'record types hidden');

    final localRows = a.store.db.select('SELECT data, secret FROM records').map((r) => '${r['data']}${latin1.decode(r['secret'] as List<int>? ?? [])}').join();
    expect(localRows.contains('hunter2!'), isFalse);
    expect(localRows.contains('PRIVATE-KEY-BODY'), isFalse);
    expect(localRows.contains('pve-secret-host'), isTrue, reason: 'metadata is plaintext locally by design');
  });

  test('locked vault: non-secret fields readable, secrets absent, no sync', () async {
    final a = device('a');
    final id = a.store.put('credential', {'label': 'x', 'username': 'u', 'password': 'p'});
    a.store.vault.lock();
    expect(a.store.get(id)!.fields, {'label': 'x', 'username': 'u'});
    expect(await a.sync(), isFalse);
    expect(server.records, isEmpty);
  });

  test('outbox replay: lost push reply is retried without duplicates or conflicts', () async {
    final a = device('a'), b = device('b');
    final id = a.store.put('host', {'nickname': 'n1'});
    server.dropNextPushReply = true;
    expect(await a.sync(), isFalse);
    expect(a.store.pendingCount, 1, reason: 'still in the outbox');
    expect(server.records, hasLength(1), reason: 'server applied it');
    expect(await a.sync(), isTrue);
    expect(a.store.pendingCount, 0);
    expect(a.store.list('conflict'), isEmpty);
    expect(server.records, hasLength(1));
    await b.sync();
    expect(b.store.get(id)!.str('nickname'), 'n1');
  });

  test('edit made while a push is in flight stays pending', () async {
    final a = device('a');
    final id = a.store.put('host', {'nickname': 'n1'});
    final f = a.sync();
    a.store.update(id, {'nickname': 'n2'});
    await f;
    await a.sync();
    final b = device('b');
    await b.sync();
    expect(b.store.get(id)!.str('nickname'), 'n2');
    expect(a.store.pendingCount, 0);
  });

  test('unchanged writes do not create pending changes', () async {
    final a = device('a');
    final id = a.store.put('host', {'nickname': 'n', 'port': 22});
    await a.sync();
    a.store.update(id, {'nickname': 'n', 'port': 22});
    expect(a.store.pendingCount, 0);
    a.store.update(id, {'port': 23});
    expect(a.store.pendingSummary().single.fields, ['port']);
  });

  test('a login without a password is sent once, and password changes still arrive', () async {
    final a = device('a'), b = device('b');
    final id = a.store.put(RecordType.credential, {'label': 'nas', 'private_key': 'k', 'password': null});
    await a.sync();
    final seq = a.store.syncRow(id)!.serverSeq;
    for (final d in [a, b, a, b, a]) {
      await d.sync();
      expect(d.store.syncRow(id)!.serverSeq, seq, reason: 'sent again though nothing changed');
    }

    b.store.update(id, {'password': 'new'});
    await b.sync();
    await a.sync();
    expect(a.store.get(id)!.get<String>('password'), 'new');
    a.store.update(id, {'password': null});
    await a.sync();
    await b.sync();
    expect(b.store.get(id)!.get<String>('password'), isNull);
    expect(b.store.get(id)!.str('private_key'), 'k');
    final cleared = a.store.syncRow(id)!.serverSeq;
    await a.sync();
    await b.sync();
    expect(b.store.syncRow(id)!.serverSeq, cleared);
  });

  test('delete vs edit across devices: deleted everywhere, edit restorable', () async {
    final a = device('a'), b = device('b');
    final id = a.store.put('host', {'nickname': 'n', 'port': 22});
    await a.sync();
    await b.sync();
    a.store.delete(id);
    b.store.update(id, {'port': 2200});
    await a.sync();
    await b.sync();
    await a.sync();
    for (final d in [a, b]) {
      expect(d.store.get(id), isNull);
      final c = d.store.list('conflict').single;
      expect(c.str('kind'), 'delete');
      expect(c.fields['snapshot'], {'nickname': 'n', 'port': 2200});
    }
  });

  test('same known host trusted offline on two devices becomes one record', () async {
    final a = device('a'), b = device('b');
    for (final d in [a, b]) {
      KnownHosts(d.store).trust('h', 22, 'ssh-ed25519', 'SHA256:x');
    }
    await a.sync();
    await b.sync();
    await a.sync();
    expect(a.store.list('known_host'), hasLength(1));
    expect(b.store.list('known_host'), hasLength(1));
    expect(a.store.list('conflict'), isEmpty);
    expect(server.records.length, 1);
  });

  test('one RSA key trusted under two signature names on two devices: no conflict', () async {
    final a = device('a'), b = device('b');
    KnownHosts(a.store).trust('h', 22, 'rsa-sha2-512', 'SHA256:rsa');
    KnownHosts(b.store).trust('h', 22, 'ssh-rsa', 'SHA256:rsa');
    await a.sync();
    await b.sync();
    await a.sync();
    for (final d in [a, b]) {
      expect(d.store.list('known_host'), hasLength(1));
      expect(d.store.list('conflict'), isEmpty);
    }
  });

  test('two devices trusting two keys for one host keep both, no collision', () async {
    final a = device('a'), b = device('b');
    KnownHosts(a.store).trust('h', 22, 'ssh-ed25519', 'SHA256:ed');
    KnownHosts(b.store).trust('h', 22, 'ecdsa-sha2-nistp256', 'SHA256:ec');
    await a.sync();
    await b.sync();
    await a.sync();
    for (final d in [a, b]) {
      final k = KnownHosts(d.store);
      expect(k.isTrusted('h', 22, 'SHA256:ed'), isTrue);
      expect(k.isTrusted('h', 22, 'SHA256:ec'), isTrue);
      expect(d.store.list('conflict'), isEmpty);
    }
  });

  test('replacing a host key on one device removes the old key on the other', () async {
    final a = device('a'), b = device('b');
    KnownHosts(a.store).trust('h', 22, 'ssh-ed25519', 'SHA256:old');
    await a.sync();
    await b.sync();
    expect(KnownHosts(b.store).isTrusted('h', 22, 'SHA256:old'), isTrue);

    KnownHosts(a.store).trust('h', 22, 'ssh-ed25519', 'SHA256:new');
    await a.sync();
    await b.sync();
    final k = KnownHosts(b.store);
    expect(k.isTrusted('h', 22, 'SHA256:old'), isFalse);
    expect(k.isTrusted('h', 22, 'SHA256:new'), isTrue);
    expect(b.store.list('conflict'), isEmpty);
  });

  test('paging: more records than one pull page', () async {
    final a = device('a'), b = device('b');
    for (var i = 0; i < 450; i++) {
      a.store.put('host', {'nickname': 'h$i'});
    }
    expect(await a.sync(), isTrue);
    expect(await b.sync(), isTrue);
    expect(b.store.list('host'), hasLength(450));
  });

  test('unreadable blobs from the server are skipped, not fatal', () async {
    final a = device('a');
    final rogue = Vault(c);
    await rogue.create('other', params: KdfParams.fast);
    await server.client('x').push([PushItem('11111111-1111-4111-8111-111111111111', 0, false, rogue.sealSync('11111111-1111-4111-8111-111111111111', utf8.encode('{}')))]);
    a.store.put('host', {'nickname': 'ok'});
    expect(await a.sync(), isTrue);
    expect(a.engine.current.unreadable, 1);
    expect(a.store.list('host'), hasLength(1));
  });

  test('revoked device stops syncing and reports it', () async {
    final a = device('a');
    a.store.put('host', {'nickname': 'x'});
    server.revoked.add('a');
    expect(await a.sync(), isFalse);
    expect(a.engine.current.phase, SyncPhase.revoked);
    expect(a.store.list('host'), hasLength(1), reason: 'local data untouched');
  });

  test('keyslot: uploaded sealed, passphrase change propagates', () async {
    final sk = SyncKey.generate(c);
    Device dev(String n) {
      final v = Vault(c)..unlockWithKey(first.exportKey());
      final s = Store.memory(v);
      s.kvSet('keyslot', slot.encode());
      return Device(s, SyncEngine(s, server.client(n), syncKey: sk));
    }

    final a = dev('a'), b = dev('b');
    await a.sync();
    expect(server.keyslot!.version, 1);
    expect(latin1.decode(server.keyslot!.blob).contains('salt'), isFalse);
    await b.sync();

    final slot2 = await a.store.vault.changePassphrase(slot, 'new passphrase', params: KdfParams.fast);
    a.store.kvSet('keyslot', slot2.encode());
    SyncEngine.markKeyslotChanged(a.store);
    await a.sync();
    expect(server.keyslot!.version, 2);
    await b.sync();
    final onB = Keyslot.decode(b.store.kvGet('keyslot')!);
    expect(await Vault(c).verify(onB, 'new passphrase'), isTrue);
    expect(await Vault(c).verify(onB, 'passphrase'), isFalse);

    // A device with the wrong sync key warns but keeps syncing records, and
    // never overwrites the keyslot it cannot read.
    final v = Vault(c)..unlockWithKey(first.exportKey());
    final s = Store.memory(v)..kvSet('keyslot', slot.encode());
    final wrong = SyncEngine(s, server.client('w'), syncKey: SyncKey.generate(c));
    final before = server.keyslot!;
    expect(await wrong.syncOnce(), isTrue);
    expect(wrong.current.phase, SyncPhase.idle);
    expect(wrong.current.keyslotUnreadable, isTrue);
    expect(server.keyslot, same(before));
  });

  test('keyslot: an unreadable server keyslot does not stop record sync', () async {
    final sk = SyncKey.generate(c);
    Device dev(String n) {
      final v = Vault(c)..unlockWithKey(first.exportKey());
      final s = Store.memory(v, now: () => clock += 10);
      s.kvSet('keyslot', slot.encode());
      return Device(s, SyncEngine(s, server.client(n), syncKey: sk));
    }

    final a = dev('a'), b = dev('b');
    expect(await a.sync(), isTrue);
    expect(await b.sync(), isTrue);

    // Any device token can replace the keyslot; garbage must not halt sync.
    server.keyslot = RemoteKeyslot(server.keyslot!.version + 1,
        Uint8List.fromList(List.filled(80, 7)));
    final garbage = server.keyslot!;
    final id = a.store.put('host', {'nickname': 'still-syncs'});
    expect(await a.sync(), isTrue);
    expect(a.engine.current.keyslotUnreadable, isTrue);
    expect(await b.sync(), isTrue);
    expect(b.store.get(id)!.str('nickname'), 'still-syncs');
    expect(b.engine.current.keyslotUnreadable, isTrue);

    // A local passphrase change is not uploaded over a keyslot it can't read.
    final slot2 = await a.store.vault.changePassphrase(slot, 'new passphrase', params: KdfParams.fast);
    a.store.kvSet('keyslot', slot2.encode());
    SyncEngine.markKeyslotChanged(a.store);
    expect(await a.sync(), isTrue);
    expect(server.keyslot, same(garbage));
    expect(a.store.kvGet('keyslot_dirty'), '1', reason: 'uploaded once the server is fixed');

    // Once a readable keyslot is back, the warning clears.
    server.keyslot = RemoteKeyslot(garbage.version + 1, SyncKey.sealKeyslot(c, sk, slot));
    expect(await b.sync(), isTrue);
    expect(b.engine.current.keyslotUnreadable, isFalse);
  });

  test('keyslot: a readable keyslot for a different vault still stops sync', () async {
    final sk = SyncKey.generate(c);
    final other = Vault(c);
    final otherSlot = await other.create('other', params: KdfParams.fast);
    server.keyslot = RemoteKeyslot(1, SyncKey.sealKeyslot(c, sk, otherSlot));
    final v = Vault(c)..unlockWithKey(first.exportKey());
    final s = Store.memory(v)..kvSet('keyslot', slot.encode());
    s.put('host', {'nickname': 'must-not-leave'});
    final e = SyncEngine(s, server.client('x'), syncKey: sk);
    expect(await e.syncOnce(), isFalse);
    expect(e.current.phase, SyncPhase.error);
    expect(server.records, isEmpty);
  });

  group('passphrase and an old keyslot on the server', () {
    late Uint8List sk;
    setUp(() => sk = SyncKey.generate(c));

    Device dev(String n, {Keyslot? from}) {
      final v = Vault(c)..unlockWithKey(first.exportKey());
      final s = Store.memory(v, now: () => clock += 10);
      s.kvSet('keyslot', (from ?? slot).encode());
      return Device(s, SyncEngine(s, server.client(n), syncKey: sk));
    }

    Keyslot on(Device d) => Keyslot.decode(d.store.kvGet('keyslot')!);

    Future<void> change(Device d, String next) async {
      final fresh = await d.store.vault
          .changePassphrase(on(d), next, params: KdfParams.fast);
      SyncEngine.markKeyslotChanged(d.store);
      d.store.kvSet('keyslot', fresh.encode());
    }

    Future<void> opensWith(Device d, String pass) async =>
        expect(await Vault(c).verify(on(d), pass), isTrue,
            reason: '"$pass" must open the vault');

    test('restoring the server does not bring the old passphrase back', () async {
      final a = dev('a'), b = dev('b');
      await a.sync();
      await b.sync();
      final backup = server.backup();
      await change(a, 'new passphrase');
      await a.sync();
      await b.sync();
      await opensWith(b, 'new passphrase');

      server.restore(backup);
      expect(await a.sync(), isTrue);
      expect(await b.sync(), isTrue);
      await opensWith(a, 'new passphrase');
      await opensWith(b, 'new passphrase');

      // The server has the new one again, so a device joining now gets it.
      final now = SyncKey.openKeyslot(c, sk, server.keyslot!.blob);
      expect(await Vault(c).verify(now, 'new passphrase'), isTrue);
      expect(await Vault(c).verify(now, 'passphrase'), isFalse);
    });

    test('an old keyslot put back under a new number is not taken', () async {
      final a = dev('a'), b = dev('b');
      await a.sync();
      await b.sync();
      final old = server.keyslot!;
      await change(a, 'new passphrase');
      await a.sync();
      await b.sync();

      server.keyslot = RemoteKeyslot(server.keyslot!.version + 5, old.blob);
      expect(await b.sync(), isTrue);
      expect(await a.sync(), isTrue);
      await opensWith(a, 'new passphrase');
      await opensWith(b, 'new passphrase');
    });

    test('a keyslot from an app before the counter: changes still arrive', () async {
      // An older app writes no counter, also when it changes the passphrase.
      Keyslot plain(Keyslot k) => Keyslot.fromJson(k.toJson()..remove('rev'));
      final a = dev('a', from: plain(slot)), b = dev('b', from: plain(slot));
      await a.sync();
      await b.sync();
      await change(a, 'second');
      await a.sync();
      await b.sync();
      await opensWith(b, 'second');

      final byOldApp = plain(await first.changePassphrase(slot, 'third', params: KdfParams.fast));
      server.keyslot = RemoteKeyslot(
          server.keyslot!.version + 1, SyncKey.sealKeyslot(c, sk, byOldApp));
      await a.sync();
      await opensWith(a, 'third');
    });

    test('changed on two devices at once: the last upload wins everywhere', () async {
      final a = dev('a'), b = dev('b');
      await a.sync();
      await b.sync();
      await change(a, 'from a, first');
      await change(a, 'from a, second');
      await change(b, 'from b');
      await a.sync();
      await b.sync();
      await a.sync();
      await b.sync();
      await opensWith(a, 'from b');
      await opensWith(b, 'from b');
    });

    test('changed again while the last change uploads: still gets sent', () async {
      final a = dev('a'), b = dev('b');
      await a.sync();
      await b.sync();
      await change(a, 'second');
      server.onKeyslotUpload = () => change(a, 'third');
      await a.sync();
      await a.sync();
      await b.sync();
      await opensWith(a, 'third');
      await opensWith(b, 'third');
    });
  });

  group('server restored from an older backup', () {
    test('a device that was ahead sends back what the server lost', () async {
      final a = device('a'), b = device('b');
      final kept = a.store.put('host', {'nickname': 'kept'});
      await a.sync();
      final backup = server.backup();

      // After the backup: a new host and an edit, synced to the server.
      final lost = a.store.put('host', {'nickname': 'lost'});
      a.store.update(kept, {'nickname': 'kept, renamed'});
      await a.sync();

      server.restore(backup);
      expect(await a.sync(), isTrue);
      expect(a.engine.current.serverRestoredMs, isNotNull);
      expect(a.store.pendingCount, 0);

      // The server has everything again: a device starting now sees it.
      expect(await b.sync(), isTrue);
      expect(b.store.get(lost)!.str('nickname'), 'lost');
      expect(b.store.get(kept)!.str('nickname'), 'kept, renamed');
      expect(b.store.list('conflict'), isEmpty);
      expect(a.store.list('conflict'), isEmpty);
    });

    test('caught even after other devices pushed past the old cursor', () async {
      final a = device('a'), b = device('b');
      a.store.put('host', {'nickname': 'one'});
      await a.sync();
      await b.sync();
      final backup = server.backup();
      for (var i = 0; i < 3; i++) {
        a.store.put('host', {'nickname': 'a$i'});
      }
      await a.sync();

      // Restored; then B, which never saw A's newer hosts, adds more than
      // A had, so the server's head is past A's cursor again.
      server.restore(backup);
      final fromB = [for (var i = 0; i < 6; i++) b.store.put('host', {'nickname': 'b$i'})];
      await b.sync();

      expect(await a.sync(), isTrue);
      expect(a.engine.current.serverRestoredMs, isNotNull);
      for (final id in fromB) {
        expect(a.store.get(id), isNotNull, reason: 'B\'s hosts reach A');
      }
      await b.sync();
      expect(b.store.list('host').map((h) => h.str('nickname')).toSet(),
          {'one', 'a0', 'a1', 'a2', 'b0', 'b1', 'b2', 'b3', 'b4', 'b5'});
    });

    test('a normal sync never looks like a restore', () async {
      final a = device('a'), b = device('b');
      final id = a.store.put('host', {'nickname': 'x'});
      for (var i = 0; i < 3; i++) {
        await a.sync();
        await b.sync();
        b.store.update(id, {'nickname': 'x$i'});
      }
      server.dropNextPushReply = true;
      a.store.update(id, {'port': 2});
      await a.sync();
      await a.sync();
      await b.sync();
      expect(a.engine.current.serverRestoredMs, isNull);
      expect(b.engine.current.serverRestoredMs, isNull);
    });

    test('an older server without the check still syncs as before', () async {
      server.oldServer = true;
      final a = device('a');
      a.store.put('host', {'nickname': 'x'});
      await a.sync();
      final backup = server.backup();
      a.store.put('host', {'nickname': 'y'});
      await a.sync();
      server.restore(backup);
      expect(await a.sync(), isTrue);
      expect(a.engine.current.serverRestoredMs, isNull);
    });
  });

  test('backup: round trip into a fresh vault, wrong passphrase and tampering fail', () async {
    final a = device('a');
    final cred = a.store.put('credential', {'label': 'l', 'username': 'u', 'password': 'pw-in-backup'});
    final gone = a.store.put('host', {'nickname': 'gone'});
    a.store.delete(gone);
    final file = await Backup.export(a.store, 'backup pass', params: KdfParams.fast);
    expect(file.contains('pw-in-backup'), isFalse);

    final v = Vault(c);
    await v.create('another device', params: KdfParams.fast);
    final fresh = Store.memory(v);
    await expectLater(Backup.import(fresh, file, 'wrong'), throwsA(isA<CryptoException>()));
    final j = jsonDecode(file) as Map<String, dynamic>;
    final data = base64.decode(j['data'] as String);
    data[40] ^= 1;
    await expectLater(Backup.import(fresh, jsonEncode({...j, 'data': base64.encode(data)}), 'backup pass'),
        throwsA(isA<CryptoException>()));
    await expectLater(Backup.import(fresh, 'not json', 'x'), throwsFormatException);

    expect(await Backup.import(fresh, file, 'backup pass'), 2);
    expect(fresh.get(cred)!.str('password'), 'pw-in-backup');
    expect(fresh.get(gone), isNull);
    expect(fresh.pendingCount, 2, reason: 'restored records sync out');
  });

  test('url policy: https required, http only for explicitly allowed LAN', () {
    expect(UrlPolicy.check('https://sync.example.com', allowInsecureLan: false), isNull);
    expect(UrlPolicy.check('http://sync.example.com', allowInsecureLan: true), isNotNull);
    expect(UrlPolicy.check('http://8.8.8.8:8080', allowInsecureLan: true), isNotNull);
    expect(UrlPolicy.check('http://10.10.11.5:8080', allowInsecureLan: false), isNotNull);
    expect(UrlPolicy.check('http://10.10.11.5:8080', allowInsecureLan: true), isNull);
    expect(UrlPolicy.check('http://192.168.1.4', allowInsecureLan: true), isNull);
    expect(UrlPolicy.check('http://172.32.0.1', allowInsecureLan: true), isNotNull);
    expect(UrlPolicy.check('http://sync.lan', allowInsecureLan: true), isNull);
    expect(UrlPolicy.check('http://localhost:8080', allowInsecureLan: true), isNull);
    expect(UrlPolicy.check('ftp://x', allowInsecureLan: true), isNotNull);
    expect(UrlPolicy.check('nonsense', allowInsecureLan: true), isNotNull);
  });
}
