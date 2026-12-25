import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_zxing/scanner.dart' as zxing;
import 'package:sshsync_core/sshsync_core.dart';

import '../services.dart';
import '../theme.dart';
import 'dialogs.dart';

/// How the home VPN stands on this device, in a few words.
(IconData, String, String) describeVpn(HomeVpn vpn) {
  if (vpn.paused != null) return (Icons.pause_circle_outline, 'Paused', vpn.paused!);
  if (!vpn.on) return (Icons.vpn_lock_outlined, 'Off', 'Hosts at home are out of reach when you are away.');
  if (vpn.failed != null) return (Icons.error_outline, 'Not connected', vpn.failed!);
  if (vpn.connected) return (Icons.vpn_lock, 'Connected', 'Only connections from this app go through it.');
  if (vpn.connecting) return (Icons.vpn_lock_outlined, 'Connecting…', 'Waiting for your home network to answer.');
  return (Icons.vpn_lock_outlined, 'On', 'Connects by itself when you are away and open a host at home.');
}

void openVpnScreen(BuildContext context) {
  unawaited(App.i.sync.learnName());
  Navigator.push(context, MaterialPageRoute<void>(builder: (_) => const VpnScreen()));
}

/// The switch, wherever it stands. Turning it on without a usable setup opens
/// the screen where one is made.
class VpnSwitch extends StatelessWidget {
  const VpnSwitch({super.key});
  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: App.i,
        builder: (context, _) => Switch(
          value: App.i.vpn.on && App.i.vpn.paused == null,
          onChanged: (v) => v ? turnOnVpn(context) : turnOffVpn(context),
        ),
      );
}

/// Turns it off, after asking when open sessions would end with it.
Future<void> turnOffVpn(BuildContext context) async {
  final n = App.i.sessions.sessions.where((s) => s.viaVpn && s.state == SessionState.connected).length;
  if (n > 0 &&
      !await confirm(context, 'Turn off the home VPN?',
          n == 1 ? 'An open session goes through it and will disconnect.' : '$n open sessions go through it and will disconnect.',
          action: 'Turn off')) {
    return;
  }
  App.i.vpn.turnOff();
}

/// The switch as a button for the top of the hosts, with the state in words.
class VpnButton extends StatelessWidget {
  const VpnButton({super.key});
  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: App.i,
        builder: (context, _) {
          final scheme = Theme.of(context).colorScheme;
          final vpn = App.i.vpn;
          final on = vpn.on && vpn.paused == null;
          final (icon, label, color) = switch (vpn) {
            _ when !vpn.on => (Icons.vpn_lock_outlined, 'VPN off', scheme.onSurfaceVariant),
            _ when vpn.paused != null => (Icons.pause_circle_outline, 'VPN paused', scheme.tertiary),
            _ when vpn.failed != null => (Icons.error_outline, 'VPN failed', scheme.error),
            _ when vpn.connected => (Icons.vpn_lock, 'VPN connected', scheme.primary),
            _ when vpn.connecting => (null, 'VPN connecting', scheme.primary),
            _ => (Icons.check_circle_outline, 'VPN on', scheme.primary),
          };
          return MediaQuery.withClampedTextScaling(
            maxScaleFactor: 1.4,
            child: Semantics(
              toggled: on,
              child: Tooltip(
                message: '${describeVpn(vpn).$3}\nTap to turn it ${on ? 'off' : 'on'}.',
                child: TextButton.icon(
                  style: TextButton.styleFrom(
                    foregroundColor: color,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    side: BorderSide(color: on ? color : scheme.outlineVariant),
                  ),
                  icon: icon == null
                      ? SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2, color: color))
                      : Icon(icon, size: 18),
                  label: Text(label),
                  onPressed: () => on ? turnOffVpn(context) : turnOnVpn(context),
                ),
              ),
            ),
          );
        },
      );
}

void turnOnVpn(BuildContext context, [String? id]) {
  final vpn = App.i.vpn;
  final missing = vpn.turnOn(id);
  if (missing == null) return;
  final all = App.i.store.vpns;
  final c = vpn.chosen ?? (all.length == 1 ? all.single : null);
  if (c == null) {
    toast(context, all.isEmpty ? 'Set up the home VPN first.' : 'Pick a setup for this device first.');
    if (context.findAncestorWidgetOfExactType<VpnScreen>() == null) openVpnScreen(context);
  } else {
    toast(context, 'Still missing: ${c.missing ?? missing}.');
    Navigator.push(context, MaterialPageRoute<void>(builder: (_) => VpnEditor(c)));
  }
}

class VpnScreen extends StatelessWidget {
  const VpnScreen({super.key});

  App get app => App.i;

  /// A key pair made here. The router only ever gets the public half.
  void _makeKey(BuildContext context) {
    final keys = app.vpn.engine.keys();
    _edit(context, VpnConfig(name: _freeName(), privateKey: keys.privateKey, publicKey: keys.publicKey));
  }

  String _freeName() {
    final base = 'Home, ${app.deviceName}'.trim();
    final taken = {for (final c in app.store.vpns) c.name};
    var name = base;
    for (var i = 2; taken.contains(name); i++) {
      name = '$base $i';
    }
    return name;
  }

  void _edit(BuildContext context, VpnConfig c) =>
      Navigator.push(context, MaterialPageRoute<void>(builder: (_) => VpnEditor(c)));

  Future<void> _import(BuildContext context) async {
    final text = await readVpnText(context);
    if (text == null || !context.mounted) return;
    final VpnConfig c;
    try {
      c = VpnConfig.parse(text);
    } on FormatException catch (e) {
      return toast(context, e.message);
    }
    if (c.privateKey == null) {
      // The router's details without a key: for a key that was made here.
      final keys = app.vpn.engine.keys();
      _edit(context, c.copyWith(name: _freeName(), privateKey: keys.privateKey, publicKey: keys.publicKey));
      return;
    }
    final String public;
    try {
      public = app.vpn.engine.keys(c.privateKey).publicKey;
    } catch (_) {
      return toast(context, 'The private key in it is not valid.');
    }
    _edit(context, c.copyWith(name: _freeName(), publicKey: public));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: app,
        builder: (context, _) {
          final scheme = Theme.of(context).colorScheme;
          final vpn = app.vpn;
          final all = app.store.vpns;
          final chosen = vpn.chosen;
          final (icon, title, text) = describeVpn(vpn);
          return Scaffold(
            appBar: AppBar(title: const Text('Home VPN')),
            body: ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 40), children: [
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 640),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Row(children: [
                          Icon(icon, color: vpn.paused != null ? scheme.tertiary : vpn.on ? scheme.primary : scheme.onSurfaceVariant),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                              Text(title, style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
                              const SizedBox(height: 4),
                              Text(text),
                            ]),
                          ),
                          const SizedBox(width: 8),
                          const VpnSwitch(),
                        ]),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                        'Reaches your own network from anywhere, through WireGuard on your router. '
                        'It carries this app\'s SSH sessions and its syncing, and nothing else on this device.',
                        style: TextStyle(color: scheme.onSurfaceVariant)),
                    _heading(context, 'Setups'),
                    if (all.isEmpty)
                      Text('None yet. Make a key here and add it to your router, or import a configuration that your router made.',
                          style: TextStyle(color: scheme.onSurfaceVariant)),
                    if (all.isNotEmpty)
                      Card(
                        child: RadioGroup<String>(
                          groupValue: chosen?.id,
                          onChanged: (id) {
                            if (id != null) turnOnVpn(context, id);
                          },
                          child: Column(children: [
                            for (final c in all)
                              ListTile(
                                leading: Radio<String>(value: c.id),
                                title: Text(c.name),
                                subtitle: Text(_about(c)),
                                trailing: const Icon(Icons.chevron_right),
                                onTap: () => _edit(context, c),
                              ),
                          ]),
                        ),
                      ),
                    const SizedBox(height: 14),
                    Wrap(spacing: 8, runSpacing: 8, children: [
                      FilledButton.tonalIcon(onPressed: () => _makeKey(context), icon: const Icon(Icons.key), label: const Text('Make a key here')),
                      OutlinedButton.icon(
                          onPressed: () => _import(context), icon: const Icon(Icons.file_open_outlined), label: const Text('Import a configuration')),
                    ]),
                    const SizedBox(height: 14),
                    Text(
                        'Give each device a setup of its own, and they can all connect at the same time. '
                        'Two devices can share one, but only the one that connected last can use it.',
                        style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 12)),
                  ]),
                ),
              ),
            ]),
          );
        },
      );

  String _about(VpnConfig c) {
    if (c.missing != null) return 'Not finished: ${c.missing} is missing';
    final me = c.users.any((u) => u.device == app.store.deviceId);
    final names = [
      if (me) 'this device',
      for (final u in c.usersBeside(app.store.deviceId)) u.name.isEmpty ? 'another device' : u.name,
    ];
    return names.isEmpty ? 'Not used yet' : 'Used by ${names.join(', ')}';
  }
}

Widget _heading(BuildContext context, String s) => Padding(
    padding: const EdgeInsets.fromLTRB(4, 22, 4, 8),
    child: Text(s.toUpperCase(),
        style: Theme.of(context)
            .textTheme
            .labelMedium
            ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant, letterSpacing: 0.8)));

/// A WireGuard configuration from a file, the clipboard or a QR code.
Future<String?> readVpnText(BuildContext context) async {
  final from = await showDialog<String>(
    context: context,
    builder: (c) => SimpleDialog(title: const Text('WireGuard configuration'), children: [
      SimpleDialogOption(
          onPressed: () => Navigator.pop(c, 'file'),
          child: const ListTile(contentPadding: EdgeInsets.zero, leading: Icon(Icons.file_open_outlined), title: Text('Choose a file'))),
      SimpleDialogOption(
          onPressed: () => Navigator.pop(c, 'paste'),
          child: const ListTile(contentPadding: EdgeInsets.zero, leading: Icon(Icons.content_paste), title: Text('Paste from the clipboard'))),
      if (Platform.isAndroid)
        SimpleDialogOption(
            onPressed: () => Navigator.pop(c, 'scan'),
            child: const ListTile(contentPadding: EdgeInsets.zero, leading: Icon(Icons.qr_code_scanner), title: Text('Scan a QR code'))),
    ]),
  );
  if (from == null || !context.mounted) return null;
  switch (from) {
    case 'file':
      final bytes = await pickFileBytes();
      return bytes == null ? null : utf8.decode(bytes, allowMalformed: true);
    case 'paste':
      return (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
    default:
      return (await zxing.scanBarcode(context,
              formats: {zxing.BarcodeFormat.qrCode}, hint: 'Scan the QR code that your router shows'))
          ?.text;
  }
}

/// One setup. New ones have no id until they are saved.
class VpnEditor extends StatefulWidget {
  final VpnConfig config;
  const VpnEditor(this.config, {super.key});
  @override
  State<VpnEditor> createState() => _VpnEditorState();
}

class _VpnEditorState extends State<VpnEditor> {
  late VpnConfig c = widget.config;
  late final name = TextEditingController(text: c.name);
  late final endpoint = TextEditingController(text: c.endpoint);
  late final serverKey = TextEditingController(text: c.serverKey);
  late final addresses = TextEditingController(text: c.addresses.join(', '));
  late final networks = TextEditingController(text: c.networks.join(', '));
  late final dns = TextEditingController(text: c.dns.join(', '));
  late final domains = TextEditingController(text: c.domains.join(', '));
  String? error;

  App get app => App.i;

  @override
  void dispose() {
    for (final t in [name, endpoint, serverKey, addresses, networks, dns, domains]) {
      t.dispose();
    }
    super.dispose();
  }

  static List<String> _items(TextEditingController t) =>
      t.text.split(RegExp(r'[,\s]+')).where((s) => s.isNotEmpty).toList();

  /// What is typed, or null with [error] set. Fields may stay empty: the
  /// router's details often come later than the key.
  VpnConfig? _read() {
    String? bad;
    void check(bool ok, String message) => ok ? null : bad ??= message;
    final e = endpoint.text.trim(), k = serverKey.text.trim();
    check(e.isEmpty || VpnConfig.splitEndpoint(e) != null, 'The router address needs a name or number and a port, like home.example.com:51820.');
    check(k.isEmpty || VpnConfig.isKey(k), "The router's public key is not a WireGuard key.");
    check(k.isEmpty || k != c.publicKey, "That is this device's own public key. The router has one of its own.");
    check(_items(addresses).every((a) => IpRange.tryParse(a) != null), "This device's address is not an IP address.");
    check(_items(networks).every((a) => IpRange.tryParse(a) != null), 'Write networks like 192.168.1.0/24, with a comma between them.');
    check(!_items(networks).any((a) => IpRange.tryParse(a)?.isEverything ?? false),
        'Name your own networks here. Traffic to the rest of the internet does not go through this VPN.');
    check(_items(dns).every((a) => InternetAddress.tryParse(a) != null), 'DNS servers have to be IP addresses.');
    check(_items(domains).every(VpnConfig.isDomain), 'Write names like lan.example.com, with a comma between them.');
    setState(() => error = bad);
    if (bad != null) return null;
    return c.copyWith(
      name: name.text.trim().isEmpty ? 'Home' : name.text.trim(),
      endpoint: e,
      serverKey: k,
      addresses: _items(addresses),
      networks: _items(networks),
      dns: _items(dns),
      domains: [for (final d in _items(domains)) d.toLowerCase()],
    );
  }

  void _save() {
    final now = _read();
    if (now == null) return;
    final fresh = c.id.isEmpty;
    final id = app.store.saveVpn(now);
    Navigator.pop(context);
    // The first finished setup on a device that has none is meant for it.
    if (fresh && now.missing == null && !app.vpn.on) app.vpn.turnOn(id);
  }

  /// Fills in what the router says about its side, for a key made here.
  Future<void> _fill() async {
    final text = await readVpnText(context);
    if (text == null || !mounted) return;
    final VpnConfig r;
    try {
      r = VpnConfig.parse(text);
    } on FormatException catch (e) {
      return toast(context, e.message);
    }
    if (r.privateKey != null) {
      final String public;
      try {
        public = app.vpn.engine.keys(r.privateKey).publicKey;
      } catch (_) {
        return toast(context, 'The private key in it is not valid.');
      }
      if (!mounted) return;
      if (public != c.publicKey &&
          !await confirm(context, 'Use its key instead?',
              'This configuration comes with a key of its own, which replaces the one made here. Do that if your router does not know the key made here.',
              action: 'Replace key')) {
        return;
      }
      if (!mounted) return;
      c = c.copyWith(privateKey: r.privateKey, publicKey: public);
    }
    setState(() {
      c = c.copyWith(presharedKey: r.presharedKey, mtu: r.mtu, keepalive: r.keepalive);
      serverKey.text = r.serverKey;
      if (r.endpoint.isNotEmpty) endpoint.text = r.endpoint;
      if (r.addresses.isNotEmpty) addresses.text = r.addresses.join(', ');
      if (r.networks.isNotEmpty) networks.text = r.networks.join(', ');
      if (r.dns.isNotEmpty) dns.text = r.dns.join(', ');
      if (r.domains.isNotEmpty) domains.text = r.domains.join(', ');
    });
  }

  Future<void> _delete() async {
    final others = c.usersBeside(app.store.deviceId);
    if (!await confirm(
        context,
        'Delete this setup?',
        others.isEmpty
            ? 'Its key is erased from the vault. Remove this device on your router too.'
            : 'Its key is erased from the vault, and ${[for (final u in others) u.name.isEmpty ? 'another device' : u.name].join(', ')} can no longer use it. '
                'Remove it on your router too.',
        action: 'Delete',
        danger: true)) {
      return;
    }
    if (!mounted) return;
    app.vpn.forget(c.id);
    app.store.delete(c.id);
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    const gap = SizedBox(height: 14);
    const code = TextStyle(fontFamily: mono, fontSize: 14);
    Widget field(TextEditingController t, String label, {String? hint, String? helper}) => TextField(
        controller: t,
        autocorrect: false,
        enableSuggestions: false,
        style: code,
        decoration: InputDecoration(labelText: label, hintText: hint, helperText: helper, helperMaxLines: 3));
    final others = c.usersBeside(app.store.deviceId);
    return Scaffold(
      appBar: AppBar(title: Text(c.id.isEmpty ? 'New VPN setup' : 'VPN setup'), actions: [
        if (c.id.isNotEmpty) IconButton(tooltip: 'Delete', icon: const Icon(Icons.delete_outline), onPressed: _delete),
        Padding(padding: const EdgeInsets.only(right: 8), child: FilledButton(onPressed: _save, child: const Text('Save'))),
      ]),
      body: ListView(padding: const EdgeInsets.fromLTRB(20, 4, 20, 40), children: [
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              if (error != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(error!, style: TextStyle(color: scheme.error))),
              gap,
              TextField(controller: name, decoration: const InputDecoration(labelText: 'Name')),
              if (others.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Row(children: [
                    Expanded(
                      child: Text(
                          'Also used by ${[for (final u in others) u.name.isEmpty ? 'another device' : u.name].join(', ')}. Only one device at a time can be connected with it.',
                          style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 12)),
                    ),
                    TextButton(
                      onPressed: () {
                        app.store.update(c.id, {for (final u in others) VpnConfig.usedField(u.device): null});
                        setState(() => c = app.store.vpn(c.id) ?? c);
                      },
                      child: const Text('No longer'),
                    ),
                  ]),
                ),
              _heading(context, 'This side'),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    const Text('Public key'),
                    const SizedBox(height: 6),
                    SelectableText(c.publicKey, style: const TextStyle(fontFamily: mono, fontSize: 13)),
                    const SizedBox(height: 10),
                    OutlinedButton.icon(
                      icon: const Icon(Icons.copy, size: 18),
                      label: const Text('Copy public key'),
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: c.publicKey));
                        toast(context, 'Public key copied');
                      },
                    ),
                    const SizedBox(height: 10),
                    Text('Add this to your router as a new WireGuard client. It is not a secret. The private key that belongs to it stays in your vault.',
                        style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 12)),
                  ]),
                ),
              ),
              gap,
              field(addresses, 'Address of this device in the VPN', hint: '192.168.2.2/32', helper: 'The router hands it out.'),
              _heading(context, 'Your router'),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                    onPressed: _fill, icon: const Icon(Icons.file_open_outlined, size: 18), label: const Text('Fill in from a configuration')),
              ),
              gap,
              field(endpoint, 'Router address and port', hint: 'home.example.com:51820', helper: 'How your router is reached from outside.'),
              gap,
              field(serverKey, "Router's public key"),
              _heading(context, 'What is behind it'),
              field(networks, 'Networks', hint: '192.168.1.0/24', helper: 'Hosts in these go through the VPN when you are away.'),
              gap,
              field(dns, 'DNS servers (optional)', hint: '192.168.1.1', helper: 'Look up names that only exist at home.'),
              gap,
              field(domains, 'Names at home (optional)', hint: 'lan.example.com', helper: 'Every name that ends in one of these is at home.'),
            ]),
          ),
        ),
      ]),
    );
  }
}

/// Above the host list while the VPN has stopped by itself.
class VpnPausedBanner extends StatelessWidget {
  const VpnPausedBanner({super.key});
  @override
  Widget build(BuildContext context) => ListenableBuilder(listenable: App.i, builder: (context, _) => _banner(context));

  Widget _banner(BuildContext context) {
    final paused = App.i.vpn.paused;
    if (paused == null) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
      child: Card(
        color: scheme.tertiary.withValues(alpha: 0.14),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
          child: Row(children: [
            Icon(Icons.vpn_lock_outlined, size: 20, color: scheme.tertiary),
            const SizedBox(width: 10),
            Expanded(child: Text(paused)),
            TextButton(onPressed: () => turnOnVpn(context), child: const Text('Turn on')),
          ]),
        ),
      ),
    );
  }
}
