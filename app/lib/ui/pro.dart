import 'package:flutter/material.dart';
import 'package:sshsync_core/sshsync_core.dart';

import '../pro.dart';
import '../services.dart';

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
  Widget build(BuildContext context) => ListenableBuilder(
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
