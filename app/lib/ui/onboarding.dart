import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_zxing/scanner.dart' as zxing;
import 'package:sshsync_core/sshsync_core.dart';
import 'package:url_launcher/url_launcher.dart';

import '../drive_auth.dart';
import '../platform.dart';
import '../services.dart';
import '../theme.dart';
import 'dialogs.dart';
import 'pro.dart';

/// Step-by-step guide to running your own sync server (store/site/server.html).
const serverGuideUrl = 'https://cstone1983.github.io/synced-ssh-client/server.html';

/// Opens the server setup guide in the browser. If no browser takes it, the
/// address is copied so it can be opened elsewhere (for example on a PC).
Future<void> openServerGuide(BuildContext context) async {
  var opened = false;
  try {
    opened = await launchUrl(Uri.parse(serverGuideUrl), mode: LaunchMode.externalApplication);
  } catch (_) {}
  if (opened || !context.mounted) return;
  await Clipboard.setData(const ClipboardData(text: serverGuideUrl));
  if (context.mounted) toast(context, 'Could not open a browser. The guide\'s address is copied.');
}

/// A small "How to set up a server" link for the sync screens.
class ServerGuideLink extends StatelessWidget {
  const ServerGuideLink({super.key});

  @override
  Widget build(BuildContext context) => TextButton.icon(
        onPressed: () => openServerGuide(context),
        icon: const Icon(Icons.help_outline, size: 18),
        label: const Text('How to set up a server'),
      );
}

/// Rough passphrase strength: 0 weak .. 3 strong. Length matters most.
int passphraseStrength(String p) {
  if (p.length < 12) return 0;
  var classes = 0;
  if (p.contains(RegExp('[a-z]'))) classes++;
  if (p.contains(RegExp('[A-Z]'))) classes++;
  if (p.contains(RegExp('[0-9]'))) classes++;
  if (p.contains(RegExp('[^A-Za-z0-9]'))) classes++;
  final words = p.trim().split(RegExp(r'\s+')).length;
  if (p.length >= 20 || words >= 4) return 3;
  if (p.length >= 16 || classes >= 3) return 2;
  return 1;
}

class PassphraseField extends StatefulWidget {
  final TextEditingController controller;
  final String label;
  final bool autofocus;
  final ValueChanged<String>? onSubmitted;
  final ValueChanged<String>? onChanged;
  final FocusNode? focusNode;
  const PassphraseField(this.controller,
      {super.key, this.label = 'Master passphrase', this.autofocus = false, this.onSubmitted, this.onChanged, this.focusNode});
  @override
  State<PassphraseField> createState() => _PassphraseFieldState();
}

class _PassphraseFieldState extends State<PassphraseField> {
  bool hidden = true;
  @override
  Widget build(BuildContext context) => TextField(
        controller: widget.controller,
        focusNode: widget.focusNode,
        autofocus: widget.autofocus,
        obscureText: hidden,
        autocorrect: false,
        enableSuggestions: false,
        onSubmitted: widget.onSubmitted,
        onChanged: widget.onChanged,
        decoration: InputDecoration(
          labelText: widget.label,
          suffixIcon: IconButton(
            tooltip: hidden ? 'Show' : 'Hide',
            icon: Icon(hidden ? Icons.visibility : Icons.visibility_off),
            onPressed: () => setState(() => hidden = !hidden),
          ),
        ),
      );
}

class _Frame extends StatelessWidget {
  final List<Widget> children;
  const _Frame(this.children);
  @override
  Widget build(BuildContext context) => Scaffold(
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
              ),
            ),
          ),
        ),
      );
}

Widget _logo(BuildContext context) => Column(children: [
      Container(
        width: 64,
        height: 64,
        decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.primary.withValues(alpha: 0.15),
            borderRadius: BorderRadius.circular(16)),
        child: Icon(Icons.terminal, size: 34, color: Theme.of(context).colorScheme.primary),
      ),
      const SizedBox(height: 16),
    ]);

class WarningBox extends StatelessWidget {
  final String text;
  final IconData icon;
  final Color? color;
  const WarningBox(this.text, {super.key, this.icon = Icons.warning_amber_rounded, this.color});
  @override
  Widget build(BuildContext context) {
    final c = color ?? Theme.of(context).colorScheme.tertiary;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
          color: c.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: c.withValues(alpha: 0.5))),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(icon, color: c, size: 20),
        const SizedBox(width: 10),
        Expanded(child: Text(text)),
      ]),
    );
  }
}

/// First run: create a vault, or join one that already exists on a server.
class OnboardingScreen extends StatefulWidget {
  const OnboardingScreen({super.key});
  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen> {
  final p1 = TextEditingController(), p2 = TextEditingController();
  bool understood = false, busy = false;
  String? error;

  Future<void> _create() async {
    if (p1.text.length < 12) return setState(() => error = 'Use at least 12 characters.');
    if (p1.text != p2.text) return setState(() => error = 'The two passphrases do not match.');
    if (!understood) return setState(() => error = 'Please confirm you understand the warning.');
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await App.i.createVault(p1.text);
    } catch (e) {
      if (mounted) setState(() => error = 'Could not create the vault.');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final strength = passphraseStrength(p1.text);
    const labels = ['Too short or weak', 'Fair', 'Good', 'Strong'];
    final colors = [t.colorScheme.error, t.colorScheme.tertiary, t.colorScheme.secondary, t.colorScheme.primary];
    return _Frame([
        _logo(context),
        Text('Create your vault', style: t.textTheme.headlineSmall, textAlign: TextAlign.center),
        const SizedBox(height: 8),
        Text('One master passphrase encrypts every password and key on this device, before anything is synced.',
            textAlign: TextAlign.center, style: TextStyle(color: t.colorScheme.onSurfaceVariant)),
        const SizedBox(height: 24),
        PassphraseField(p1, autofocus: true, onChanged: (_) => setState(() {})),
        if (p1.text.isNotEmpty) ...[
          const SizedBox(height: 8),
          Row(children: [
            Expanded(
                child: LinearProgressIndicator(
                    value: (strength + 1) / 4, color: colors[strength], minHeight: 4, borderRadius: BorderRadius.circular(2))),
            const SizedBox(width: 12),
            Text(labels[strength], style: t.textTheme.labelMedium),
          ]),
        ],
        const SizedBox(height: 12),
        PassphraseField(p2, label: 'Repeat passphrase', onSubmitted: (_) => _create()),
        const SizedBox(height: 16),
        const WarningBox('If you lose this passphrase, your data cannot be recovered. There is no reset. '
            'Keep an encrypted backup (Settings → Backup) somewhere safe.'),
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: understood,
          onChanged: (v) => setState(() => understood = v ?? false),
          title: const Text('I understand it cannot be recovered'),
        ),
        if (error != null)
          Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(error!, style: TextStyle(color: t.colorScheme.error))),
        FilledButton(
          onPressed: busy ? null : _create,
          child: busy
              ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
              : const Text('Create vault'),
        ),
        const SizedBox(height: 8),
        TextButton(
          onPressed: busy
              ? null
              : () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                      // Joining another device's vault is sync, which is Pro in the Play build.
                      builder: (_) => App.i.sync.connectable ? const JoinScreen(firstRun: true, drive: true) : const ProScreen(reason: ProFeature.sync))),
          child: const Text('I already have a vault on another device'),
        ),
      ]);
  }
}

class UnlockScreen extends StatefulWidget {
  const UnlockScreen({super.key});
  @override
  State<UnlockScreen> createState() => _UnlockScreenState();
}

class _UnlockScreenState extends State<UnlockScreen> with WidgetsBindingObserver {
  final pass = TextEditingController();
  final focus = FocusNode();
  bool busy = false;
  String? error;

  /// Ask for the finger without a tap: once when this screen opens, and once
  /// more after a time in the background if Android refused the key. Only
  /// while the app is in front: the Keystore holds the key back while the
  /// phone is locked.
  bool _ask = App.i.biometricEnabled, _refused = false;

  /// Counts the prompts: only the latest one's answer is shown. An open prompt
  /// does not hold up the passphrase, since the plugin is slow to notice, or
  /// never tells, that it was closed.
  int _prompts = 0;

  @override
  void initState() {
    super.initState();
    error = _lost(App.i.biometricLost);
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _askOnce());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _askOnce();
    } else if (state == AppLifecycleState.hidden && _refused) {
      _ask = App.i.biometricEnabled;
    }
  }

  void _askOnce() {
    final state = WidgetsBinding.instance.lifecycleState;
    if (!mounted || !_ask || busy || (state != null && state != AppLifecycleState.resumed)) return;
    _ask = false;
    _biometric();
  }

  static String? _lost(BioRead? why) => switch (why) {
        BioRead.changed => 'Fingerprint unlock is off, because the fingerprints on this phone changed. '
            'Unlock with your passphrase to turn it on again.',
        BioRead.missing => 'Fingerprint unlock is off, because this phone no longer has its key. '
            'Unlock with your passphrase to turn it on again.',
        _ => null,
      };

  Future<void> _biometric() async {
    if (busy) return;
    final n = ++_prompts;
    setState(() => error = null);
    final r = await App.i.unlockWithBiometrics();
    if (n != _prompts) return;
    _refused = r == BioUnlock.failed;
    if (mounted) {
      setState(() {
        error = switch (r) {
          BioUnlock.unlocked => null,
          BioUnlock.cancelled => 'Not unlocked. Try your fingerprint again, or enter your passphrase.',
          BioUnlock.failed => 'Android did not release the key this time. Fingerprint unlock is still on. '
              'Lock and unlock your phone and try again, or enter your passphrase.',
          BioUnlock.reset => _lost(App.i.biometricLost),
        };
      });
    }
  }

  Future<void> _unlock() async {
    if (pass.text.isEmpty || busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await App.i.unlock(pass.text);
    } on CryptoException {
      if (mounted) {
        setState(() => error = 'Wrong passphrase.');
        pass.clear();
        focus.requestFocus();
      }
    } on KeyslotDamaged {
      if (mounted) {
        setState(() => error = 'That passphrase is right, but the key it opens is damaged. '
            '${App.i.biometricEnabled ? 'Unlock with your fingerprint and change the passphrase' : 'Change the passphrase on another device that is still unlocked'}'
            ' to repair it. If you can\'t, you need an exported backup.');
      }
    } catch (_) {
      if (mounted) setState(() => error = 'Could not unlock.');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final active = App.i.sessions.activeCount;
    return _Frame([
      _logo(context),
      Text('Vault locked', style: t.textTheme.headlineSmall, textAlign: TextAlign.center),
      const SizedBox(height: 8),
      if (active > 0)
        Text('$active SSH session${active == 1 ? ' is' : 's are'} still running.',
            textAlign: TextAlign.center, style: TextStyle(color: t.colorScheme.onSurfaceVariant)),
      const SizedBox(height: 24),
      PassphraseField(pass, focusNode: focus, autofocus: !App.i.biometricEnabled, onSubmitted: (_) => _unlock()),
      if (error != null)
        Padding(padding: const EdgeInsets.only(top: 12), child: Text(error!, style: TextStyle(color: t.colorScheme.error))),
      const SizedBox(height: 16),
      FilledButton(
        onPressed: busy ? null : _unlock,
        child: busy
            ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
            : const Text('Unlock'),
      ),
      if (App.i.biometricEnabled) ...[
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: busy ? null : _biometric,
          icon: const Icon(Icons.fingerprint),
          label: const Text('Use fingerprint or face'),
        ),
      ],
    ]);
  }
}

/// Connect to a sync server. [firstRun]: this device has no vault yet and
/// downloads one. Otherwise the unlocked local vault is connected.
class JoinScreen extends StatefulWidget {
  final bool firstRun;

  /// Start on Google Drive rather than a server.
  final bool drive;
  const JoinScreen({super.key, required this.firstRun, this.drive = false});
  @override
  State<JoinScreen> createState() => _JoinScreenState();
}

class _JoinScreenState extends State<JoinScreen> {
  final url = TextEditingController(), code = TextEditingController(), sk = TextEditingController();
  final pass = TextEditingController(), pin = TextEditingController();
  late final name = TextEditingController(text: _defaultName());
  bool insecure = false, busy = false, advanced = false, sending = false;
  late bool drive = widget.drive && App.i.sync.driveAvailable;
  String? error, sent;

  @override
  void dispose() {
    // Leaving after a wrong passphrase: remove the device it enrolled.
    if (widget.firstRun) App.i.sync.abandonJoin();
    super.dispose();
  }

  static String _defaultName() {
    try {
      return Platform.localHostname;
    } catch (_) {
      return Platform.isAndroid ? 'Android' : 'Device';
    }
  }

  void _applyInvite(Map<String, dynamic> j) => setState(() {
        drive = j['drive'] == true && App.i.sync.driveAvailable;
        error = null;
        url.text = '${j['url'] ?? ''}';
        code.text = '${j['code'] ?? ''}';
        sk.text = '${j['sk'] ?? ''}';
        pin.text = '${j['pin'] ?? ''}';
        insecure = j['insecure'] == true;
      });

  Future<void> _scan() async {
    // zxing-cpp on the device: no ML Kit, no Google Play services and no
    // network, so scanning sends nothing anywhere.
    final text = (await zxing.scanBarcode(context,
            formats: {zxing.BarcodeFormat.qrCode}, hint: 'Scan the QR from Sync > Add device'))
        ?.text;
    if (text == null || !mounted) return;
    final j = SyncService.parseInvite(text);
    if (j == null) return toast(context, 'That is not an SSH Sync enrollment code.');
    _applyInvite(j);
  }

  void _fail(String message) {
    if (mounted) setState(() => error = message);
  }

  /// The server sends a one-time code to its owner's Telegram; the user types
  /// it in below. Needs only the server address.
  Future<void> _requestCode() async {
    final sync = App.i.sync;
    final problem = sync.checkUrl(url.text, insecure);
    if (problem != null) return setState(() => error = problem);
    var deviceName = name.text.trim().isEmpty ? _defaultName() : name.text.trim();
    if (deviceName.length > 64) deviceName = deviceName.substring(0, 64);
    setState(() {
      sending = true;
      error = null;
      sent = null;
    });
    try {
      await sync.requestCode(url.text, deviceName, allowInsecure: insecure, pin: pin.text.trim());
      if (mounted) setState(() => sent = 'Code sent. Check Telegram and type it below.');
    } on ApiException catch (e) {
      _fail(switch (e.code) {
        'not_available' => 'This server is not set up to send codes. Run "sshsync enroll-code" on the server instead.',
        'not_found' => 'This server is too old to send codes. Update it, or run "sshsync enroll-code" on the server.',
        'rate_limited' => 'Too many codes requested. Wait a few minutes and try again.',
        'notify_failed' => 'The server could not send the code. Try again in a moment.',
        _ => e.message,
      });
    } on OfflineException {
      _fail('Could not reach the server. Check the address'
          '${pin.text.isEmpty ? ' (a self-signed certificate needs its fingerprint under Advanced)' : ''}.');
    } on StateError catch (e) {
      _fail(e.message);
    } catch (_) {
      _fail('Could not request a code.');
    } finally {
      if (mounted) setState(() => sending = false);
    }
  }

  Future<void> _goDrive() async {
    final sync = App.i.sync;
    if (widget.firstRun && sk.text.trim().isEmpty) {
      return setState(() => error = 'Enter the sync key from your other device.');
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      if (widget.firstRun) {
        await sync.joinDrive(sk.text, pass.text, name.text);
      } else {
        await sync.connectDrive(name.text, syncKeyText: sk.text.trim().isEmpty ? null : sk.text);
      }
      if (mounted) Navigator.pop(context);
    } on DriveSignInException catch (e) {
      _fail(e.message);
    } on CryptoException {
      _fail('Wrong master passphrase.');
    } on FormatException catch (e) {
      _fail(e.message);
    } on StateError catch (e) {
      _fail(e.message);
    } on ApiException catch (e) {
      _fail(e.message);
    } on OfflineException {
      _fail('Could not reach Google Drive. Check the connection and try again.');
    } catch (_) {
      _fail('Could not connect to Google Drive.');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _go() async {
    if (drive) return _goDrive();
    final sync = App.i.sync;
    final problem = sync.checkUrl(url.text, insecure);
    if (problem != null) return setState(() => error = problem);
    if (code.text.trim().isEmpty) return setState(() => error = 'Enter the enrollment code.');
    setState(() {
      busy = true;
      error = null;
    });
    try {
      if (widget.firstRun) {
        await sync.joinExisting(url.text, code.text, sk.text, pass.text, name.text.trim(),
            allowInsecure: insecure, pin: pin.text.trim());
      } else {
        await sync.enroll(url.text, code.text, name.text.trim(),
            syncKeyText: sk.text, allowInsecure: insecure, pin: pin.text.trim());
      }
      if (mounted) Navigator.pop(context);
    } on CryptoException {
      setState(() => error = 'Wrong master passphrase.');
    } on FormatException catch (e) {
      setState(() => error = e.message);
    } on ApiException catch (e) {
      setState(() => error = e.code == 'invalid_code'
          ? 'That enrollment code is wrong, used or expired.'
          : e.code == 'rate_limited'
              ? 'Too many attempts. Wait a minute and try again.'
              : e.message);
    } on OfflineException {
      setState(() => error = 'Could not reach the server. Check the address'
          '${pin.text.isEmpty ? ' (a self-signed certificate needs its fingerprint under Advanced)' : ''}.');
    } on StateError catch (e) {
      setState(() => error = e.message);
    } catch (e) {
      setState(() => error = 'Enrollment failed.');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final http = url.text.trim().toLowerCase().startsWith('http://');
    return Scaffold(
        appBar: AppBar(
            title: Text(widget.firstRun
                ? 'Join existing vault'
                : drive
                    ? 'Sync with Google Drive'
                    : 'Connect to sync server')),
        body: ListView(padding: const EdgeInsets.all(20), children: [
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                if (App.i.sync.driveAvailable) ...[
                  SegmentedButton<bool>(
                    segments: const [
                      ButtonSegment(value: true, icon: Icon(Icons.add_to_drive), label: Text('Google Drive')),
                      ButtonSegment(value: false, icon: Icon(Icons.dns_outlined), label: Text('My server')),
                    ],
                    selected: {drive},
                    onSelectionChanged: busy
                        ? null
                        : (v) => setState(() {
                              drive = v.first;
                              error = null;
                            }),
                  ),
                  const SizedBox(height: 16),
                ],
                if (drive) ...[
                  Text(
                      widget.firstRun
                          ? 'Sign in to the same Google account as your other device. You will need the sync key '
                              '(Sync > Add device on the other device) and your master passphrase.'
                          : 'You will pick a Google account. SSH Sync can only see its own hidden folder in that Drive, '
                              'not your files, and it only ever stores encrypted data there.',
                      style: TextStyle(color: t.colorScheme.onSurfaceVariant)),
                  const SizedBox(height: 16),
                ],
                if (Platform.isAndroid) ...[
                  OutlinedButton.icon(onPressed: busy ? null : _scan, icon: const Icon(Icons.qr_code_scanner), label: const Text('Scan QR from another device')),
                  const SizedBox(height: 8),
                ],
                OutlinedButton.icon(
                  onPressed: busy
                      ? null
                      : () async {
                          final text = await askText(context, 'Paste enrollment text',
                              body: 'On an enrolled device: Sync → Add device → Copy.', label: 'Enrollment text');
                          final j = text == null ? null : SyncService.parseInvite(text.trim());
                          if (!context.mounted || text == null) return;
                          j == null ? toast(context, 'That is not an SSH Sync enrollment text.') : _applyInvite(j);
                        },
                  icon: const Icon(Icons.content_paste),
                  label: const Text('Paste enrollment text'),
                ),
                if (!drive) ...[
                  const SizedBox(height: 12),
                  const Align(alignment: Alignment.centerLeft, child: ServerGuideLink()),
                  const SizedBox(height: 8),
                  TextField(
                      controller: url,
                      keyboardType: TextInputType.url,
                      autocorrect: false,
                      onChanged: (_) => setState(() {}),
                      decoration: const InputDecoration(labelText: 'Server address', hintText: 'https://sync.example.com')),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: busy || sending || url.text.trim().isEmpty ? null : _requestCode,
                      icon: sending
                          ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.send),
                      label: const Text('Send code to Telegram'),
                    ),
                  ),
                  if (sent != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Text(sent!, style: t.textTheme.bodySmall?.copyWith(color: t.colorScheme.primary)),
                    ),
                  const SizedBox(height: 4),
                  TextField(
                      controller: code,
                      autocorrect: false,
                      textCapitalization: TextCapitalization.characters,
                      style: const TextStyle(fontFamily: mono),
                      decoration: const InputDecoration(labelText: 'One-time enrollment code', hintText: 'XXXXX-XXXXX')),
                ],
                const SizedBox(height: 12),
                TextField(
                    controller: sk,
                    autocorrect: false,
                    maxLines: 2,
                    minLines: 1,
                    style: const TextStyle(fontFamily: mono, fontSize: 13),
                    decoration: InputDecoration(
                        labelText: widget.firstRun
                            ? 'Sync key'
                            : drive
                                ? 'Sync key (only if another device already syncs with this Drive)'
                                : 'Sync key (only if the server already has a vault)',
                        helperText: '52 characters, shown under Sync → Add device',
                        helperMaxLines: 2)),
                if (widget.firstRun) ...[const SizedBox(height: 12), PassphraseField(pass)],
                const SizedBox(height: 12),
                TextField(controller: name, decoration: const InputDecoration(labelText: 'Name for this device')),
                if (http && !drive && Platform.isAndroid) ...[
                  const SizedBox(height: 12),
                  const WarningBox('On Android, sync works only over HTTPS: Android blocks plain HTTP. '
                      'Use the server\'s https:// address.'),
                ],
                if (http && !drive && !Platform.isAndroid) ...[
                  const SizedBox(height: 12),
                  WarningBox('Plain HTTP sends your device token unencrypted. Your vault contents stay encrypted, '
                      'but anyone on the network could use the token to read or overwrite the encrypted data. '
                      'Only allowed for addresses on your own network.'),
                  SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      value: insecure,
                      onChanged: (v) => setState(() {
                        insecure = v;
                        error = null;
                      }),
                      title: const Text('Allow insecure LAN sync')),
                ],
                if (!drive)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton(onPressed: () => setState(() => advanced = !advanced), child: Text(advanced ? 'Hide advanced' : 'Advanced')),
                  ),
                if (advanced && !drive)
                  TextField(
                      controller: pin,
                      autocorrect: false,
                      style: const TextStyle(fontFamily: mono, fontSize: 13),
                      decoration: const InputDecoration(
                          labelText: 'Certificate SHA-256 fingerprint (optional)',
                          helperText: 'For a self-signed or private-CA certificate. Hex, with or without colons.',
                          helperMaxLines: 2)),
                if (error != null)
                  Padding(padding: const EdgeInsets.only(top: 12), child: Text(error!, style: TextStyle(color: t.colorScheme.error))),
                const SizedBox(height: 20),
                FilledButton(
                  onPressed: busy ? null : _go,
                  child: busy
                      ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                      : Text(widget.firstRun
                          ? 'Join'
                          : drive
                              ? 'Sign in to Google and connect'
                              : 'Connect'),
                ),
              ]),
            ),
          ),
        ]),
      );
  }
}
