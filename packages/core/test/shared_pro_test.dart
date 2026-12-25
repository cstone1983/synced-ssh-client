// Pro bought on Android reaching the other devices of the same vault.
import 'package:sshsync_core/sshsync_core.dart';
import 'package:test/test.dart';

import 'fake_server.dart';

void main() {
  const sub = ProCatalog.subscriptionId;
  const life = ProCatalog.lifetimeId;
  final day0 = DateTime.utc(2026, 12, 21, 12);
  DateTime day(num n) => day0.add(Duration(minutes: (n * 24 * 60).round()));

  late SodiumCrypto c;
  late FakeServer server;
  late Vault first;
  late Keyslot slot;
  var clock = 1000000;

  Entitlement owns(String product, DateTime at) =>
      Entitlement.fromPurchases([PurchaseRecord(product, PurchaseState.purchased)], at);
  Entitlement nothing(DateTime at) => Entitlement.fromPurchases(const [], at);
  bool proRecord(RecState r) => SharedPro.isRecord(r.type, r.fields);

  setUpAll(() async => c = await SodiumCrypto.load());
  setUp(() async {
    server = FakeServer();
    first = Vault(c);
    slot = await first.create('passphrase', params: KdfParams.fast);
  });

  ({Store store, SyncEngine engine}) device(String name) {
    final v = Vault(c)..unlockWithKey(first.exportKey());
    final s = Store.memory(v, now: () => clock += 10)..kvSet('keyslot', slot.encode());
    return (store: s, engine: SyncEngine(s, server.client(name)));
  }

  test('nothing is written before the store answered, or for someone who never had Pro', () {
    final phone = device('phone');
    expect(SharedPro.publish(phone.store, Entitlement.none), isFalse);
    expect(SharedPro.publish(phone.store, nothing(day0)), isFalse);
    expect(phone.store.list(RecordType.setting), isEmpty);
    expect(SharedPro.find(phone.store).pro, isFalse);
  });

  test('a purchase on the phone is found on the PC, and its end too', () async {
    final phone = device('phone'), pc = device('pc');
    expect(SharedPro.publish(phone.store, owns(sub, day0)), isTrue);
    await phone.engine.syncOnce();
    await pc.engine.syncOnce();
    final e = SharedPro.find(pc.store);
    expect(e.pro, isTrue);
    expect(e.productId, sub);
    expect(e.checkedAt, day0);

    expect(SharedPro.publish(phone.store, nothing(day(3))), isTrue);
    await phone.engine.syncOnce();
    await pc.engine.syncOnce();
    expect(SharedPro.find(pc.store).pro, isFalse);
  });

  test('the date is renewed once a day, not on every start', () {
    final s = device('phone').store;
    expect(SharedPro.publish(s, owns(sub, day0)), isTrue);
    expect(SharedPro.publish(s, owns(sub, day(0.5))), isFalse);
    expect(SharedPro.publish(s, owns(sub, day(1))), isTrue);
    expect(SharedPro.publish(s, owns(life, day(1.1))), isTrue, reason: 'another product is news');
    expect(s.list(RecordType.setting), hasLength(1), reason: 'one record per device');
  });

  test('a tablet without Pro does not switch off the phone\'s, and nothing conflicts', () async {
    final phone = device('phone'), tablet = device('tablet'), pc = device('pc');
    SharedPro.publish(phone.store, owns(sub, day0));
    SharedPro.publish(tablet.store, owns(sub, day(1)));
    SharedPro.publish(tablet.store, nothing(day(2)));
    for (final d in [phone, tablet, pc, phone]) {
      await d.engine.syncOnce();
    }
    for (final d in [phone, pc]) {
      expect(SharedPro.find(d.store).checkedAt, day0);
      expect(d.store.list(RecordType.conflict), isEmpty);
    }
  });

  test('lifetime outranks a subscription; the freshest subscription wins', () async {
    final a = device('a'), b = device('b'), pc = device('pc');
    SharedPro.publish(a.store, owns(sub, day(9)));
    SharedPro.publish(b.store, owns(sub, day(2)));
    for (final d in [a, b, pc]) {
      await d.engine.syncOnce();
    }
    expect(SharedPro.find(pc.store).checkedAt, day(9));
    SharedPro.publish(b.store, owns(life, day(3)));
    await b.engine.syncOnce();
    await pc.engine.syncOnce();
    expect(SharedPro.find(pc.store).lifetime, isTrue);
  });

  test('a damaged or unknown record counts for nothing', () {
    final s = device('pc').store;
    for (final v in [null, 'yes', {'product': life}, {'product': 'other', 'checked': day0.toIso8601String()}]) {
      s.put(RecordType.setting, {'key': SharedPro.settingKey, 'value': v});
    }
    expect(SharedPro.find(s).pro, isFalse);
  });

  group('looking without syncing', () {
    test('brings in the Pro record and nothing else, and sends nothing', () async {
      final phone = device('phone'), pc = device('pc');
      final host = phone.store.put(RecordType.host, {'nickname': 'nas'});
      await phone.engine.syncOnce();
      final mine = pc.store.put(RecordType.host, {'nickname': 'local'});

      expect(await pc.engine.lookFor(proRecord), isTrue);
      expect(SharedPro.find(pc.store).pro, isFalse);
      expect(pc.store.get(host), isNull);
      expect(server.records, isNot(contains(mine)));

      SharedPro.publish(phone.store, owns(life, day0));
      await phone.engine.syncOnce();
      expect(await pc.engine.lookFor(proRecord), isTrue);
      expect(SharedPro.find(pc.store).lifetime, isTrue);
      expect(pc.store.get(host), isNull);

      // Then the first real sync brings everything, from the start.
      expect(await pc.engine.syncOnce(), isTrue);
      expect(pc.store.get(host)!.str('nickname'), 'nas');
      expect(server.records, contains(mine));
      expect(pc.engine.current.serverRestoredMs, isNull);
      expect(pc.store.list(RecordType.conflict), isEmpty);
    });

    test('a sync asked for meanwhile runs after it', () async {
      final phone = device('phone'), pc = device('pc');
      final host = phone.store.put(RecordType.host, {'nickname': 'nas'});
      await phone.engine.syncOnce();
      final look = pc.engine.lookFor(proRecord);
      expect(await pc.engine.syncOnce(), isTrue);
      expect(await look, isTrue);
      expect(pc.store.get(host), isNotNull);
    });

    test('starts again after the server went back to an older copy', () async {
      final phone = device('phone'), other = device('other'), pc = device('pc');
      final empty = server.backup();
      for (final n in ['a', 'b', 'c']) {
        phone.store.put(RecordType.host, {'nickname': n});
      }
      await phone.engine.syncOnce();
      await pc.engine.lookFor(proRecord);
      server.restore(empty);
      // The record lands on a change number the PC had already read past.
      SharedPro.publish(other.store, owns(life, day0));
      await other.engine.syncOnce();
      expect(await pc.engine.lookFor(proRecord), isTrue);
      expect(SharedPro.find(pc.store).lifetime, isTrue);
    });
  });
}
