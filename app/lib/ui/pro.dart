import 'package:flutter/material.dart';
import 'package:sshsync_core/sshsync_core.dart';
import 'package:url_launcher/url_launcher.dart';

import '../pro.dart';
import '../services.dart';
import 'dialogs.dart';
import 'hosts.dart' show timeAgo;
import 'onboarding.dart' show JoinScreen;

/// The Android app, where Pro is bought.
const androidAppUrl = 'https://play.google.com/store/apps/details?id=dev.sshsync.sshsync';

/// Opens the Pro screen from a locked feature.
Future<void> showPro(BuildContext context, ProFeature reason) =>
    Navigator.push(context, MaterialPageRoute<void>(builder: (_) => ProScreen(reason: reason)));

/// Marks a feature that needs Pro.
class ProBadge extends StatelessWidget {
  const ProBadge({super.key});
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(borderRadius: BorderRadius.circular(6), border: Border.all(color: scheme.primary)),
      child: Text('PRO', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: scheme.primary)),
    );
  }
}

/// What SSH Sync Pro adds, and the three ways to buy it.
class ProScreen extends StatefulWidget {
  /// The feature that brought the user here, if any.
  final ProFeature? reason;
  const ProScreen({super.key, this.reason});

  @override
  State<ProScreen> createState() => _ProScreenState();
}

const _planNames = {
  ProPlan.monthly: ('Monthly', 'per month'),
  ProPlan.yearly: ('Yearly', 'per year'),
  ProPlan.lifetime: ('Lifetime', 'once, yours to keep'),
};

class _ProScreenState extends State<ProScreen> {
  ProPlan plan = ProPlan.yearly;
  bool restoring = false;

  ProService get pro => App.i.pro;

  @override
  Widget build(BuildContext context) => ProService.fromPhone ? _PhonePro(widget.reason) : _store(context);

  Widget _store(BuildContext context) => ListenableBuilder(
        listenable: pro,
        builder: (context, _) {
          final t = Theme.of(context);
          final scheme = t.colorScheme;
          final e = pro.entitlement;
          return Scaffold(
            appBar: AppBar(title: const Text('SSH Sync Pro')),
            body: ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 40), children: [
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 560),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    if (pro.isPro) ...[
                      Card(
                        child: ListTile(
                          leading: Icon(Icons.verified, color: scheme.primary),
                          title: const Text('You have SSH Sync Pro'),
                          subtitle: Text(e.lifetime
                              ? 'Lifetime purchase. Thank you!'
                              : 'Subscription through Google Play. Manage or cancel it in the Play Store under Payments & subscriptions.'),
                        ),
                      ),
                    ] else ...[
                      Text(
                        widget.reason == ProFeature.sync ? 'Sync your devices with Pro' : 'Unlock SSH Sync Pro',
                        style: t.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 8),
                      Text('Hosts, keys, the terminal, port forwards, jump hosts and encrypted backups stay free, with no limits.',
                          style: TextStyle(color: scheme.onSurfaceVariant)),
                      const SizedBox(height: 16),
                      const _Feature(Icons.sync, 'Sync between devices',
                          'Your phone, tablet and PC stay in step through a server you run. Everything is encrypted on the device first.'),
                      const _Feature(Icons.auto_awesome, 'Everything added to Pro later', 'New Pro features come to you at no extra cost.'),
                      const SizedBox(height: 16),
                      for (final p in ProPlan.values) _PlanTile(p, selected: plan == p, price: pro.price(p), onTap: () => setState(() => plan = p)),
                      const SizedBox(height: 12),
                      if (e.pending)
                        const Padding(
                          padding: EdgeInsets.only(bottom: 12),
                          child: Text('Your purchase is waiting on payment. Pro turns on as soon as Google Play confirms it.'),
                        ),
                      FilledButton(
                        onPressed: pro.buying || !pro.available ? null : () => pro.buy(plan),
                        child: pro.buying
                            ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                            : Text('Continue with ${_planNames[plan]!.$1.toLowerCase()}'),
                      ),
                      if (!pro.available && ProService.sells)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text('Google Play isn\'t reachable right now.', style: TextStyle(color: scheme.error)),
                        ),
                      const SizedBox(height: 8),
                      Text(
                        plan == ProPlan.lifetime
                            ? 'One payment through Google Play.'
                            : 'Billed through Google Play and renews automatically until you cancel. '
                                'Cancel any time in the Play Store under Payments & subscriptions.',
                        style: t.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ],
                    if (pro.error != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: Text(pro.error!, style: TextStyle(color: scheme.error)),
                      ),
                    const SizedBox(height: 8),
                    TextButton(
                      onPressed: restoring || !ProService.sells
                          ? null
                          : () async {
                              setState(() => restoring = true);
                              try {
                                await pro.refresh();
                              } finally {
                                if (mounted) setState(() => restoring = false);
                              }
                              if (context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                                    content: Text(pro.isPro ? 'Pro is on for this Google account.' : 'No Pro purchase found for this Google account.')));
                              }
                            },
                      child: Text(restoring ? 'Checking…' : 'Restore purchases'),
                    ),
                  ]),
                ),
              ),
            ]),
          );
        },
      );
}

/// Windows: what Pro adds here, and how one bought on Android reaches this PC.
class _PhonePro extends StatefulWidget {
  final ProFeature? reason;
  const _PhonePro(this.reason);
  @override
  State<_PhonePro> createState() => _PhoneProState();
}

class _PhoneProState extends State<_PhonePro> {
  bool checking = false;

  Future<void> _check() async {
    setState(() => checking = true);
    final ok = await App.i.sync.syncNow();
    if (!mounted) return;
    setState(() => checking = false);
    if (App.i.pro.isPro) return;
    toast(context, ok ? 'No Pro in this vault yet.' : 'Could not check. See the Sync screen for the reason.');
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: App.i,
        builder: (context, _) {
          final pro = App.i.pro, sync = App.i.sync;
          final t = Theme.of(context);
          final scheme = t.colorScheme;
          final e = pro.entitlement;
          Widget step(int n, String text) => Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  CircleAvatar(
                      radius: 12,
                      backgroundColor: scheme.primary.withValues(alpha: 0.15),
                      child: Text('$n', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: scheme.primary))),
                  const SizedBox(width: 12),
                  Expanded(child: Text(text)),
                ]),
              );
          return Scaffold(
            appBar: AppBar(title: const Text('SSH Sync Pro')),
            body: ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 40), children: [
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 560),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    if (pro.isPro)
                      Card(
                        child: ListTile(
                          leading: Icon(Icons.verified, color: scheme.primary),
                          title: const Text('You have SSH Sync Pro'),
                          subtitle: Text(e.lifetime
                              ? 'Lifetime, bought in the Android app. Thank you!'
                              : 'Subscription in the Android app, confirmed ${timeAgo(e.checkedAt?.millisecondsSinceEpoch)}. '
                                  'Open SSH Sync on your phone about once a month so it can confirm it again.'),
                        ),
                      )
                    else ...[
                      Text(
                        switch (widget.reason) {
                          ProFeature.sync => 'Sync your devices with Pro',
                          ProFeature.forwards => 'Port forwards come with Pro',
                          ProFeature.splitView => 'Split view comes with Pro',
                          ProFeature.themes => 'More terminal themes with Pro',
                          _ => 'Unlock SSH Sync Pro',
                        },
                        style: t.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 8),
                      Text(
                          e.pro
                              ? 'Your phone last confirmed Pro ${timeAgo(e.checkedAt?.millisecondsSinceEpoch)}. '
                                  'Open SSH Sync on the phone and let it sync, then check again here.'
                              : 'Hosts, tabs, keys, imports and encrypted backups stay free. Pro is bought once in the Android app and covers this PC too.',
                          style: TextStyle(color: scheme.onSurfaceVariant)),
                      const SizedBox(height: 16),
                      const _Feature(Icons.sync, 'Sync between devices',
                          'Your phone, tablet and PC stay in step. Everything is encrypted on the device first.'),
                      const _Feature(Icons.swap_horiz, 'Port forwards', 'Local, remote and SOCKS, saved with each host.'),
                      const _Feature(Icons.vertical_split_outlined, 'Split view', 'Two sessions side by side.'),
                      const _Feature(Icons.palette_outlined, 'Terminal themes', 'The other colour schemes in Settings.'),
                      const SizedBox(height: 16),
                      Text('How to turn it on', style: t.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
                      const SizedBox(height: 4),
                      step(1, 'Get SSH Sync Pro in the Android app.'),
                      step(2, sync.configured ? 'Connect the phone to the same vault: Sync, then Add device, on this PC.' : 'Connect this PC and the phone to the same vault.'),
                      step(3, 'Pro turns on here by itself within a couple of minutes.'),
                      const SizedBox(height: 12),
                      if (sync.configured)
                        FilledButton(onPressed: checking ? null : _check, child: Text(checking ? 'Checking…' : 'Check now'))
                      else
                        FilledButton(
                          onPressed: () => Navigator.push(
                              context, MaterialPageRoute<void>(builder: (_) => JoinScreen(firstRun: false, drive: sync.driveAvailable))),
                          child: const Text('Connect this PC'),
                        ),
                      const SizedBox(height: 8),
                      TextButton(
                        onPressed: () => launchUrl(Uri.parse(androidAppUrl), mode: LaunchMode.externalApplication),
                        child: const Text('Open the Android app on Google Play'),
                      ),
                    ],
                  ]),
                ),
              ),
            ]),
          );
        },
      );
}

class _Feature extends StatelessWidget {
  final IconData icon;
  final String title, body;
  const _Feature(this.icon, this.title, this.body);

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(icon, color: scheme.primary),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
            const SizedBox(height: 2),
            Text(body, style: TextStyle(color: scheme.onSurfaceVariant)),
          ]),
        ),
      ]),
    );
  }
}

class _PlanTile extends StatelessWidget {
  final ProPlan plan;
  final bool selected;
  final String price;
  final VoidCallback onTap;
  const _PlanTile(this.plan, {required this.selected, required this.price, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (name, period) = _planNames[plan]!;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: selected ? scheme.primary.withValues(alpha: 0.12) : scheme.surfaceContainerHigh,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: selected ? scheme.primary : scheme.outlineVariant, width: selected ? 2 : 1),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Row(children: [
              Icon(selected ? Icons.radio_button_checked : Icons.radio_button_off, color: selected ? scheme.primary : scheme.onSurfaceVariant),
              const SizedBox(width: 12),
              Expanded(
                child: Row(children: [
                  Text(name, style: const TextStyle(fontWeight: FontWeight.w600)),
                  if (plan == ProPlan.yearly) ...[
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      decoration: BoxDecoration(color: scheme.primary, borderRadius: BorderRadius.circular(20)),
                      child: Text('Best value', style: TextStyle(color: scheme.onPrimary, fontSize: 12, fontWeight: FontWeight.w600)),
                    ),
                  ],
                ]),
              ),
              Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                Text(price, style: const TextStyle(fontWeight: FontWeight.w700)),
                Text(period, style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 12)),
              ]),
            ]),
          ),
        ),
      ),
    );
  }
}
