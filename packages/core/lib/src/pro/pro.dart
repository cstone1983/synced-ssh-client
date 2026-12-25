/// SSH Sync Pro: what it unlocks, what it costs, and who has it.
///
/// Pure Dart, so the rules that decide whether a feature is unlocked are
/// tested without a store. The app feeds in what Google Play reports and
/// asks [ProGate.allows] before showing a Pro feature.
library;

import 'dart:convert';

import '../store/schema.dart';
import '../store/store.dart';

/// Features that need SSH Sync Pro in builds that sell it.
enum ProFeature {
  /// Sync between devices, through any backend (own server or a cloud).
  sync,

  /// Extra terminal themes and fonts.
  themes,

  /// Saved command snippets.
  snippets,

  /// Port forwards (local, remote and SOCKS). Free on Android.
  forwards,

  /// Two sessions side by side. Free on Android.
  splitView;

  /// What Pro unlocks in the Android app. Everything else there is free.
  static const android = {sync, snippets};

  /// What Pro unlocks in the Windows app, whose free version is basic:
  /// hosts, tabs, keys, imports and backups. Jump hosts stay free, because
  /// without its jump host a server can't be reached at all.
  static const windows = {sync, snippets, forwards, splitView, themes};
}

/// Prices and product ids, in one place.
///
/// Play is the source of truth for the price a buyer sees; it formats it in
/// their currency. These US prices are what the Play Console is set up with
/// and what the app shows if Play's catalog can't be read.
class ProCatalog {
  /// The one subscription product, with two base plans.
  static const subscriptionId = 'sshsync_pro';
  static const monthlyPlanId = 'monthly';
  static const yearlyPlanId = 'yearly';

  /// A one-time purchase that never expires.
  static const lifetimeId = 'sshsync_pro_lifetime';

  static const fallbackPrices = {
    ProPlan.monthly: r'$2.99',
    ProPlan.yearly: r'$19.99',
    ProPlan.lifetime: r'$29.99',
  };
}

enum ProPlan { monthly, yearly, lifetime }

/// One purchase as the store reports it.
class PurchaseRecord {
  final String productId;
  final PurchaseState status;

  /// Whether the app has acknowledged it to Play. Play refunds a purchase
  /// that is not acknowledged within three days.
  final bool acknowledged;

  const PurchaseRecord(this.productId, this.status, {this.acknowledged = true});
}

enum PurchaseState { purchased, pending, cancelled, error }

/// Whether this user has Pro, and why.
class Entitlement {
  final bool pro;

  /// The product that grants it, when [pro] is true.
  final String? productId;

  /// A purchase is waiting on payment (cash at a shop, a bank transfer).
  final bool pending;

  /// When the store last confirmed this. Null for the built-in states.
  final DateTime? checkedAt;

  const Entitlement._(this.pro, this.productId, this.pending, this.checkedAt);

  static const none = Entitlement._(false, null, false, null);

  bool get lifetime => productId == ProCatalog.lifetimeId;

  /// What a phone tells the other devices of its vault about its purchase;
  /// see [SharedPro].
  factory Entitlement.shared(String productId, DateTime confirmedAt) =>
      Entitlement._(true, productId, false, confirmedAt);

  /// Works out the entitlement from what the store reports right now.
  ///
  /// Play only reports subscriptions that are active (including a grace
  /// period), so an owned subscription counts. Lifetime outranks a
  /// subscription, so a buyer who has both is shown lifetime.
  factory Entitlement.fromPurchases(Iterable<PurchaseRecord> purchases, DateTime now) {
    String? product;
    var pending = false;
    for (final p in purchases) {
      if (p.productId != ProCatalog.lifetimeId && p.productId != ProCatalog.subscriptionId) {
        continue;
      }
      switch (p.status) {
        case PurchaseState.purchased:
          if (product != ProCatalog.lifetimeId) product = p.productId;
        case PurchaseState.pending:
          pending = true;
        case PurchaseState.cancelled || PurchaseState.error:
          break;
      }
    }
    return Entitlement._(product != null, product, product == null && pending, now);
  }

  String encode() => jsonEncode({
        'pro': pro,
        'product': productId,
        'pending': pending,
        'checked': checkedAt?.toUtc().toIso8601String(),
      });

  static Entitlement decode(String? s) {
    if (s == null) return none;
    try {
      final m = jsonDecode(s) as Map<String, dynamic>;
      final checked = m['checked'] as String?;
      return Entitlement._(
        m['pro'] == true,
        m['product'] as String?,
        m['pending'] == true,
        checked == null ? null : DateTime.parse(checked),
      );
    } catch (_) {
      return none;
    }
  }
}

/// Decides what is unlocked.
///
/// When [enforced] is false (sideloaded, Windows and test builds, which
/// have no store), every feature is unlocked. In a Play build the last
/// entitlement the store confirmed is kept, so Pro keeps working offline.
/// A subscription that the store has not confirmed for [grace]
/// stops counting until it is checked again; lifetime never lapses.
class ProGate {
  final bool enforced;
  static const offlineGrace = Duration(days: 14);

  /// The features this build keeps for Pro.
  final Set<ProFeature> paid;

  /// How long a subscription counts after it was last confirmed.
  final Duration grace;

  Entitlement _entitlement;

  ProGate({
    required this.enforced,
    this.paid = ProFeature.android,
    this.grace = offlineGrace,
    Entitlement cached = Entitlement.none,
  }) : _entitlement = cached;

  Entitlement get entitlement => _entitlement;

  /// Records what the store just reported. Returns true if it changed.
  bool update(Entitlement e) {
    final changed = e.pro != _entitlement.pro ||
        e.productId != _entitlement.productId ||
        e.pending != _entitlement.pending;
    _entitlement = e;
    return changed;
  }

  bool isPro(DateTime now) {
    if (!enforced) return true;
    final e = _entitlement;
    if (!e.pro) return false;
    if (e.lifetime) return true;
    final checked = e.checkedAt;
    return checked != null && now.difference(checked) <= grace;
  }

  bool allows(ProFeature feature, DateTime now) => !paid.contains(feature) || isPro(now);
}

/// One Pro for both apps: a purchase made on Android also counts on Windows.
///
/// There is no account system. A phone that has Pro writes that into the
/// vault, as an ordinary setting record, sealed and synced like every other
/// record, and the Windows app reads it there. Each phone or tablet writes
/// only its own record, so two of them never conflict and one without Pro
/// can't switch off the other's.
///
/// The record says which product and when Google Play last confirmed it.
/// Lifetime never lapses. A subscription counts for [grace] after that, so
/// the phone has to open and sync about once a month; when it ends, the
/// phone says so with its last sync.
///
/// Someone who edits their own vault can fake this, as someone with a
/// patched phone can fake the purchase itself (store/billing.md). It can't
/// touch anyone else.
class SharedPro {
  static const settingKey = 'pro';
  static const grace = Duration(days: 30);

  /// How often a phone renews the date in its record. Each write is synced
  /// to every device, so not on every start.
  static const renewEvery = Duration(days: 1);

  static String _id(Store store) => store.vault.deterministicId('setting|$settingKey|${store.deviceId}');

  /// On a device that asked the store: tells the vault what it found. Does
  /// nothing when there is nothing new to say. The vault must be unlocked.
  static bool publish(Store store, Entitlement e) {
    final checked = e.checkedAt;
    if (checked == null) return false; // The store has not answered yet.
    final old = _read(store.get(_id(store)));
    if (!e.pro && (old == null || old.product == null)) return false;
    if (e.pro && old != null && old.product == e.productId && checked.difference(old.checked) < renewEvery) {
      return false;
    }
    store.put(
      RecordType.setting,
      id: _id(store),
      {
        'key': settingKey,
        'value': {'product': e.pro ? e.productId : null, 'checked': checked.toUtc().toIso8601String()},
      },
    );
    return true;
  }

  /// The best Pro any phone has put in this vault, or [Entitlement.none].
  static Entitlement find(Store store) {
    ({String? product, DateTime checked})? best;
    for (final r in store.list(RecordType.setting)) {
      if (!isRecord(r.type, r.fields)) continue;
      final p = _read(r);
      if (p == null || p.product == null) continue;
      if (p.product == ProCatalog.lifetimeId) return Entitlement.shared(p.product!, p.checked);
      if (best == null || p.checked.isAfter(best.checked)) best = p;
    }
    return best == null ? Entitlement.none : Entitlement.shared(best.product!, best.checked);
  }

  /// Whether a record is one of these, for a device that isn't syncing and
  /// only looks for them.
  static bool isRecord(String type, Map<String, dynamic> fields) =>
      type == RecordType.setting && fields['key'] == settingKey;

  static ({String? product, DateTime checked})? _read(Rec? r) {
    final v = r?.fields['value'];
    if (v is! Map) return null;
    final product = v['product'], checked = DateTime.tryParse('${v['checked']}');
    if (checked == null) return null;
    final known = product == ProCatalog.lifetimeId || product == ProCatalog.subscriptionId;
    return (product: known ? product as String : null, checked: checked);
  }
}
