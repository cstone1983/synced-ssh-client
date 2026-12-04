import 'package:sshsync_core/sshsync_core.dart';
import 'package:test/test.dart';

void main() {
  final now = DateTime.utc(2026, 12, 4, 12);
  const sub = ProCatalog.subscriptionId;
  const life = ProCatalog.lifetimeId;

  group('Entitlement.fromPurchases', () {
    test('no purchases: free', () {
      final e = Entitlement.fromPurchases(const [], now);
      expect(e.pro, isFalse);
      expect(e.pending, isFalse);
    });

    test('an active subscription grants Pro', () {
      final e = Entitlement.fromPurchases(const [PurchaseRecord(sub, PurchaseStatus.purchased)], now);
      expect(e.pro, isTrue);
      expect(e.productId, sub);
      expect(e.lifetime, isFalse);
    });

    test('lifetime outranks a subscription, in either order', () {
      for (final list in [
        const [PurchaseRecord(sub, PurchaseStatus.purchased), PurchaseRecord(life, PurchaseStatus.purchased)],
        const [PurchaseRecord(life, PurchaseStatus.purchased), PurchaseRecord(sub, PurchaseStatus.purchased)],
      ]) {
        final e = Entitlement.fromPurchases(list, now);
        expect(e.lifetime, isTrue);
      }
    });

    test('a pending purchase is not Pro yet', () {
      final e = Entitlement.fromPurchases(const [PurchaseRecord(life, PurchaseStatus.pending)], now);
      expect(e.pro, isFalse);
      expect(e.pending, isTrue);
    });

    test('pending next to an owned product shows as owned', () {
      final e = Entitlement.fromPurchases(
          const [PurchaseRecord(sub, PurchaseStatus.purchased), PurchaseRecord(life, PurchaseStatus.pending)], now);
      expect(e.pro, isTrue);
      expect(e.pending, isFalse);
    });

    test('cancelled, failed and unknown products grant nothing', () {
      final e = Entitlement.fromPurchases(const [
        PurchaseRecord(sub, PurchaseStatus.cancelled),
        PurchaseRecord(life, PurchaseStatus.error),
        PurchaseRecord('some_other_app_item', PurchaseStatus.purchased),
      ], now);
      expect(e.pro, isFalse);
    });

    test('round-trips through encode and decode', () {
      final e = Entitlement.fromPurchases(const [PurchaseRecord(sub, PurchaseStatus.purchased)], now);
      final d = Entitlement.decode(e.encode());
      expect(d.pro, isTrue);
      expect(d.productId, sub);
      expect(d.checkedAt, now);
    });

    test('garbage or nothing decodes to free', () {
      expect(Entitlement.decode(null).pro, isFalse);
      expect(Entitlement.decode('not json').pro, isFalse);
      expect(Entitlement.decode('[1,2]').pro, isFalse);
    });
  });

  group('ProGate', () {
    test('unenforced builds unlock everything', () {
      final gate = ProGate(enforced: false);
      for (final f in ProFeature.values) {
        expect(gate.allows(f, now), isTrue);
      }
    });

    test('free user in a Play build is locked out of every Pro feature', () {
      final gate = ProGate(enforced: true);
      for (final f in ProFeature.values) {
        expect(gate.allows(f, now), isFalse);
      }
    });

    test('a subscriber is unlocked', () {
      final gate = ProGate(enforced: true);
      gate.update(Entitlement.fromPurchases(const [PurchaseRecord(sub, PurchaseStatus.purchased)], now));
      expect(gate.allows(ProFeature.sync, now), isTrue);
    });

    test('a subscription keeps working offline for the grace period, then lapses', () {
      final gate = ProGate(
          enforced: true,
          cached: Entitlement.fromPurchases(const [PurchaseRecord(sub, PurchaseStatus.purchased)], now));
      expect(gate.isPro(now.add(ProGate.offlineGrace)), isTrue);
      expect(gate.isPro(now.add(ProGate.offlineGrace + const Duration(minutes: 1))), isFalse);
    });

    test('lifetime never lapses offline', () {
      final gate = ProGate(
          enforced: true,
          cached: Entitlement.fromPurchases(const [PurchaseRecord(life, PurchaseStatus.purchased)], now));
      expect(gate.isPro(now.add(const Duration(days: 3650))), isTrue);
    });

    test('a cached Pro without a check time does not count for a subscription', () {
      final cached = Entitlement.decode('{"pro":true,"product":"$sub"}');
      expect(ProGate(enforced: true, cached: cached).isPro(now), isFalse);
    });

    test('an expired subscription (store stops reporting it) locks again', () {
      final gate = ProGate(enforced: true);
      gate.update(Entitlement.fromPurchases(const [PurchaseRecord(sub, PurchaseStatus.purchased)], now));
      final changed = gate.update(Entitlement.fromPurchases(const [], now.add(const Duration(days: 31))));
      expect(changed, isTrue);
      expect(gate.isPro(now.add(const Duration(days: 31))), isFalse);
    });

    test('update reports no change when nothing changed', () {
      final gate = ProGate(enforced: true);
      final e = Entitlement.fromPurchases(const [PurchaseRecord(sub, PurchaseStatus.purchased)], now);
      expect(gate.update(e), isTrue);
      expect(gate.update(e), isFalse);
    });
  });
}
