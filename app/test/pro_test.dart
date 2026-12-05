import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_android/billing_client_wrappers.dart';
import 'package:in_app_purchase_android/in_app_purchase_android.dart';
import 'package:sshsync/main.dart';
import 'package:sshsync/pro.dart';
import 'package:sshsync/services.dart';
import 'package:sshsync/ui/dialogs.dart';
import 'package:sshsync/ui/pro.dart';
import 'package:sshsync/ui/sync.dart';
import 'package:sshsync_core/sshsync_core.dart';

ProductDetailsWrapper _sub(List<(String, String?)> offers) => ProductDetailsWrapper(
      description: '',
      name: 'SSH Sync Pro',
      productId: ProCatalog.subscriptionId,
      productType: ProductType.subs,
      title: 'SSH Sync Pro',
      subscriptionOfferDetails: [
        for (final (plan, offer) in offers)
          SubscriptionOfferDetailsWrapper(
            basePlanId: plan,
            offerId: offer,
            offerTags: const [],
            offerIdToken: '$plan-$offer',
            pricingPhases: const [
              PricingPhaseWrapper(
                billingCycleCount: 0,
                billingPeriod: 'P1M',
                formattedPrice: r'$2.99',
                priceAmountMicros: 2990000,
                priceCurrencyCode: 'USD',
                recurrenceMode: RecurrenceMode.infiniteRecurring,
              ),
            ],
          ),
      ],
    );

PurchaseDetails _purchase(String id, PurchaseStatus status, {bool pendingComplete = false}) => PurchaseDetails(
      productID: id,
      verificationData: PurchaseVerificationData(localVerificationData: '', serverVerificationData: '', source: 'test'),
      transactionDate: null,
      status: status,
    )..pendingCompletePurchase = pendingComplete;

void main() {
  group('ProService mapping from Play', () {
    test('each base plan maps to its plan; promotional offers are skipped', () {
      final details = GooglePlayProductDetails.fromProductDetails(_sub([
        (ProCatalog.monthlyPlanId, null),
        (ProCatalog.yearlyPlanId, null),
        (ProCatalog.yearlyPlanId, 'intro-half-price'),
        ('weekly', null),
      ]));
      expect(details.map(ProService.planOf).toList(), [ProPlan.monthly, ProPlan.yearly, null, null]);
    });

    test('the lifetime product maps to lifetime, anything else to nothing', () {
      ProductDetails plain(String id) =>
          ProductDetails(id: id, title: '', description: '', price: r'$1', rawPrice: 1, currencyCode: 'USD');
      expect(ProService.planOf(plain(ProCatalog.lifetimeId)), ProPlan.lifetime);
      expect(ProService.planOf(plain('something_else')), isNull);
      // A subscription that didn't come from Play's billing client can't be read.
      expect(ProService.planOf(plain(ProCatalog.subscriptionId)), isNull);
    });

    test('purchase states map across, restored counting as owned', () {
      PurchaseState state(PurchaseStatus s) => ProService.recordOf(_purchase(ProCatalog.lifetimeId, s)).status;
      expect(state(PurchaseStatus.purchased), PurchaseState.purchased);
      expect(state(PurchaseStatus.restored), PurchaseState.purchased);
      expect(state(PurchaseStatus.pending), PurchaseState.pending);
      expect(state(PurchaseStatus.canceled), PurchaseState.cancelled);
      expect(state(PurchaseStatus.error), PurchaseState.error);
      expect(ProService.recordOf(_purchase(ProCatalog.subscriptionId, PurchaseStatus.purchased, pendingComplete: true)).acknowledged,
          isFalse);
    });

    test('the cached entitlement is read back on start', () {
      final kv = <String, String?>{};
      final now = DateTime.now();
      kv['pro_entitlement'] =
          Entitlement.fromPurchases(const [PurchaseRecord(ProCatalog.lifetimeId, PurchaseState.purchased)], now).encode();
      ProService.enforceForTests = true;
      addTearDown(() => ProService.enforceForTests = null);
      final pro = ProService((k) => kv[k], (k, v) => kv[k] = v);
      expect(pro.isPro, isTrue);
      expect(pro.allows(ProFeature.sync), isTrue);
      expect(ProService((_) => null, (_, _) {}).isPro, isFalse);
    });

    test('prices fall back to the catalog when Play has not answered', () {
      final pro = ProService((_) => null, (_, _) {});
      expect(pro.price(ProPlan.monthly), r'$2.99');
      expect(pro.price(ProPlan.yearly), r'$19.99');
      expect(pro.price(ProPlan.lifetime), r'$29.99');
    });

    test('builds without a store unlock everything', () {
      expect(ProService.sells, isFalse);
      expect(ProService((_) => null, (_, _) {}).allows(ProFeature.sync), isTrue);
    });
  });

  group('Pro gate in the app (as the Play build runs it)', () {
    late Directory dir;
    setUpAll(() async {
      ProService.enforceForTests = true;
      dir = Directory.systemTemp.createTempSync('sshsync_pro_');
      final app = await App.start(DialogPrompts(navKey), directory: dir.path);
      await app.createVault('correct horse battery staple');
    });
    tearDownAll(() {
      ProService.enforceForTests = null;
      dir.deleteSync(recursive: true);
    });

    testWidgets('a free user sees sync as Pro, with no way to connect', (tester) async {
      expect(App.i.sync.allowed, isFalse);
      await tester.pumpWidget(MaterialApp(navigatorKey: navKey, home: const SyncScreen()));
      await tester.pump();
      expect(find.text('Sync is part of SSH Sync Pro'), findsOneWidget);
      expect(find.text('Connect to server'), findsNothing);
      await tester.tap(find.text('See Pro'));
      await tester.pumpAndSettle();
      expect(find.byType(ProScreen), findsOneWidget);
      expect(find.text('Sync your devices with Pro'), findsOneWidget);
      for (final price in ProCatalog.fallbackPrices.values) {
        expect(find.text(price), findsOneWidget);
      }
    });

    testWidgets('a subscriber can connect, and sync pauses when Pro ends', (tester) async {
      final pro = App.i.pro;
      pro.gate.update(Entitlement.fromPurchases(
          const [PurchaseRecord(ProCatalog.subscriptionId, PurchaseState.purchased)], DateTime.now()));
      expect(App.i.sync.allowed, isTrue);
      await tester.pumpWidget(MaterialApp(navigatorKey: navKey, home: const SyncScreen()));
      await tester.pump();
      expect(find.text('Connect to server'), findsOneWidget);
      expect(find.text('How to set up a server'), findsOneWidget);

      // Pretend this device was set up for sync, then Pro lapses.
      App.i.store.kvSetJson('sync', {'url': 'https://sync.example'});
      pro.gate.update(Entitlement.fromPurchases(const [], DateTime.now()));
      App.i.touch();
      await tester.pump();
      expect(find.text('Sync is paused'), findsOneWidget);
      expect(find.text('Add device'), findsNothing);
      expect(find.text('Disconnect'), findsOneWidget);
      App.i.store.kvSetJson('sync', {});
    });
  });
}
