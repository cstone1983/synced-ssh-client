/// SSH Sync Pro: what it unlocks, what it costs, and who has it.
///
/// Pure Dart, so the rules that decide whether a feature is unlocked are
/// tested without a store. The app feeds in what Google Play reports and
/// asks [ProGate.allows] before showing a Pro feature.
library;

import 'dart:convert';

/// Features that need SSH Sync Pro in builds that sell it.
enum ProFeature {
  /// Sync between devices, through any backend (own server or a cloud).
  sync,

  /// Extra terminal themes and fonts.
  themes,

  /// Saved command snippets.
  snippets,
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
  final PurchaseStatus status;

  /// Whether the app has acknowledged it to Play. Play refunds a purchase
  /// that is not acknowledged within three days.
  final bool acknowledged;

  const PurchaseRecord(this.productId, this.status, {this.acknowledged = true});
}

enum PurchaseStatus { purchased, pending, cancelled, error }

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
        case PurchaseStatus.purchased:
          if (product != ProCatalog.lifetimeId) product = p.productId;
        case PurchaseStatus.pending:
          pending = true;
        case PurchaseStatus.cancelled || PurchaseStatus.error:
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
/// A subscription that the store has not confirmed for [offlineGrace]
/// stops counting until it is checked again; lifetime never lapses.
class ProGate {
  final bool enforced;
  static const offlineGrace = Duration(days: 14);

  Entitlement _entitlement;

  ProGate({required this.enforced, Entitlement cached = Entitlement.none}) : _entitlement = cached;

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
    return checked != null && now.difference(checked) <= offlineGrace;
  }

  bool allows(ProFeature feature, DateTime now) => isPro(now);
}
