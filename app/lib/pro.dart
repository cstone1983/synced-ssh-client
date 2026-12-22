import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_android/in_app_purchase_android.dart';
import 'package:sshsync_core/sshsync_core.dart';

/// SSH Sync Pro through Google Play Billing.
///
/// Only the Play build sells Pro (built with `--dart-define=STORE=play`
/// and `--dart-define=PRO_ENFORCE=true`).
/// Sideloaded builds have no store, so [ProGate] unlocks everything there
/// and nothing here talks to Play.
///
/// The Windows app has no store either, and everything in it is free for now.
/// If that is separated later, Pro bought on Android covers it, and it reads
/// that from the vault the devices share ([fromPhone], [SharedPro]).
///
/// Purchases are checked on the device: Play's billing service is the
/// source of truth and the app asks it on every start and after every
/// purchase. Whether you have Pro goes into your own encrypted vault, for the
/// Windows app; nothing about a purchase is sent anywhere else.
class ProService extends ChangeNotifier {
  static const _store = String.fromEnvironment('STORE');
  static const _cacheKey = 'pro_entitlement';

  /// Pro is switched off in the first Play uploads: sync is free while the
  /// Pro products don't exist yet and Drive sync isn't built. The release
  /// workflow passes `--dart-define=PRO_ENFORCE=true` once it should sell.
  static const _enforce = bool.fromEnvironment('PRO_ENFORCE');

  /// Whether this build sells Pro.
  static bool get sells => _store == 'play' && _enforce && !kIsWeb && Platform.isAndroid;

  /// Whether this build gets Pro from an Android device in the same vault:
  /// the Windows app, if the owner has its Pro features separated. Off for
  /// now, so everything is unlocked there (WINDOWS_PRO_ENFORCE in ci.yml,
  /// apart from the Play build's switch; store/billing.md).
  final bool fromPhone = fromPhoneForTests ?? (_enforce && !kIsWeb && Platform.isWindows);

  /// Whether this build asks Play and so can tell the vault's other devices.
  bool get tellsVault => gate.enforced && !fromPhone;

  /// Lets tests run the gate as the Play build does.
  @visibleForTesting
  static bool? enforceForTests;

  /// Lets tests run the gate as the Windows build does.
  @visibleForTesting
  static bool? fromPhoneForTests;

  final String? Function(String key) _read;
  final void Function(String key, String? value) _write;

  /// Called when Pro turns on or off, so sync can start or stop.
  VoidCallback? onEntitlementChanged;

  /// Called with every answer from Play, so it can be passed on to the
  /// other devices in the vault.
  void Function(Entitlement e)? onConfirmed;

  late final ProGate gate;

  /// Play's catalog, by plan. Empty until loaded or when Play is unreachable.
  final Map<ProPlan, ProductDetails> products = {};

  /// Play billing could be reached.
  bool available = false;

  /// A purchase is being made.
  bool buying = false;

  /// The last error to show, if any.
  String? error;

  StreamSubscription<List<PurchaseDetails>>? _sub;

  ProService(this._read, this._write) {
    final cached = Entitlement.decode(_read(_cacheKey));
    gate = fromPhone
        ? ProGate(enforced: true, paid: ProFeature.windows, grace: SharedPro.grace, cached: cached)
        : ProGate(enforced: enforceForTests ?? sells, cached: cached);
    _wasPro = isPro;
  }

  late bool _wasPro;

  /// Windows: looks in the (unlocked) vault for Pro bought on Android.
  void readVault(Store store) {
    if (!fromPhone) return;
    final e = SharedPro.find(store);
    // A subscription also ends by time passing, with nothing new to read.
    if (e.productId == entitlement.productId && e.checkedAt == entitlement.checkedAt && isPro == _wasPro) return;
    _apply(e);
  }

  bool allows(ProFeature feature) => gate.allows(feature, DateTime.now());
  bool get isPro => gate.isPro(DateTime.now());
  Entitlement get entitlement => gate.entitlement;

  /// The price to show for a plan, in the buyer's currency when Play said.
  String price(ProPlan plan) => products[plan]?.price ?? ProCatalog.fallbackPrices[plan]!;

  Future<void> start() async {
    if (!sells || _sub != null) return;
    final iap = InAppPurchase.instance;
    _sub = iap.purchaseStream.listen(_onPurchases, onError: (Object e) {
      error = 'Google Play: $e';
      notifyListeners();
    });
    available = await iap.isAvailable();
    notifyListeners();
    if (!available) return;
    await Future.wait([_loadProducts(), refresh()]);
  }

  Future<void> _loadProducts() async {
    final r = await InAppPurchase.instance
        .queryProductDetails({ProCatalog.subscriptionId, ProCatalog.lifetimeId});
    for (final p in r.productDetails) {
      final plan = planOf(p);
      if (plan != null) products[plan] = p;
    }
    notifyListeners();
  }

  /// Which plan a Play product is. A subscription comes back once per
  /// offer; only each base plan's plain offer is used.
  @visibleForTesting
  static ProPlan? planOf(ProductDetails p) {
    if (p.id == ProCatalog.lifetimeId) return ProPlan.lifetime;
    if (p.id != ProCatalog.subscriptionId || p is! GooglePlayProductDetails) return null;
    final i = p.subscriptionIndex;
    final offers = p.productDetails.subscriptionOfferDetails;
    if (i == null || offers == null || i >= offers.length) return null;
    final o = offers[i];
    if (o.offerId != null) return null;
    return switch (o.basePlanId) {
      ProCatalog.monthlyPlanId => ProPlan.monthly,
      ProCatalog.yearlyPlanId => ProPlan.yearly,
      _ => null,
    };
  }

  /// Asks Play what this account owns. This is also "Restore purchases":
  /// Play ties purchases to the Google account, not the device.
  Future<void> refresh() async {
    if (!sells) return;
    final addition = InAppPurchase.instance
        .getPlatformAddition<InAppPurchaseAndroidPlatformAddition>();
    final r = await addition.queryPastPurchases();
    if (r.error != null) {
      // Keep what was last confirmed; the gate's offline grace applies.
      error = 'Couldn\'t reach Google Play. Pro stays as it was.';
      notifyListeners();
      return;
    }
    error = null;
    for (final p in r.pastPurchases) {
      await _acknowledge(p);
    }
    _apply(Entitlement.fromPurchases(r.pastPurchases.map(recordOf), DateTime.now()));
  }

  /// Asks Play again if its last answer is half a day old. An app that is
  /// left running would otherwise never renew what it tells the vault.
  Future<void> refreshIfStale() async {
    if (!sells || !available) return;
    final at = entitlement.checkedAt;
    if (at != null && DateTime.now().difference(at) < const Duration(hours: 12)) return;
    try {
      await refresh();
    } catch (_) {}
  }

  static PurchaseRecord recordOf(PurchaseDetails p) => PurchaseRecord(
        p.productID,
        switch (p.status) {
          PurchaseStatus.purchased || PurchaseStatus.restored => PurchaseState.purchased,
          PurchaseStatus.pending => PurchaseState.pending,
          PurchaseStatus.canceled => PurchaseState.cancelled,
          PurchaseStatus.error => PurchaseState.error,
        },
        acknowledged: !p.pendingCompletePurchase,
      );

  /// Play refunds a purchase that isn't acknowledged within three days.
  Future<void> _acknowledge(PurchaseDetails p) async {
    if (p.pendingCompletePurchase && p.status != PurchaseStatus.pending) {
      await InAppPurchase.instance.completePurchase(p);
    }
  }

  Future<void> buy(ProPlan plan) async {
    final p = products[plan];
    if (p == null) {
      error = 'Google Play has no price for this plan yet. Try again in a moment.';
      notifyListeners();
      return;
    }
    error = null;
    buying = true;
    notifyListeners();
    try {
      // A subscription and a lifetime purchase are both "non-consumable":
      // bought once and kept.
      await InAppPurchase.instance
          .buyNonConsumable(purchaseParam: GooglePlayPurchaseParam(productDetails: p));
    } catch (e) {
      buying = false;
      error = 'Google Play: $e';
      notifyListeners();
    }
  }

  Future<void> _onPurchases(List<PurchaseDetails> list) async {
    for (final p in list) {
      if (p.status == PurchaseStatus.error) {
        error = p.error?.message ?? 'The purchase failed.';
      }
      await _acknowledge(p);
    }
    buying = false;
    // The stream only carries what changed; ask Play for the whole picture.
    await refresh();
    notifyListeners();
  }

  void _apply(Entitlement e) {
    gate.update(e);
    _write(_cacheKey, e.encode());
    onConfirmed?.call(e);
    final changed = isPro != _wasPro;
    _wasPro = isPro;
    if (changed) onEntitlementChanged?.call();
    notifyListeners();
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }
}
