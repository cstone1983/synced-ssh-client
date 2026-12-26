import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:sshsync_core/sshsync_core.dart';

import '../platform.dart';
import '../services.dart';
import '../theme.dart';

/// Lets the user pick one file and returns its bytes (null if cancelled).
Future<Uint8List?> pickFileBytes() async {
  final f = await FilePicker.pickFile();
  return f == null ? null : await f.xFile.readAsBytes();
}

void toast(BuildContext context, String message) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}

Future<bool> confirm(BuildContext context, String title, String body,
    {String action = 'OK', bool danger = false}) async {
  final r = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(title),
      content: Text(body),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
        FilledButton(
          style: danger
              ? FilledButton.styleFrom(
                  backgroundColor: Theme.of(c).colorScheme.error,
                  foregroundColor: Theme.of(c).colorScheme.onError)
              : null,
          onPressed: () => Navigator.pop(c, true),
          child: Text(action),
        ),
      ],
    ),
  );
  return r ?? false;
}

/// Asks again who is there, although the app is unlocked: the fingerprint
/// where fingerprint unlock is on, otherwise (or when that is cancelled or
/// fails) the master passphrase. False if cancelled, or if the app locked
/// meanwhile.
Future<bool> confirmOwner(BuildContext context, String title, {required String action}) async {
  final app = App.i;
  if (app.biometricEnabled && await app.checkBiometrics()) return app.unlocked;
  if (!app.unlocked || !context.mounted) return false;
  final ok = await showDialog<bool>(context: context, builder: (_) => _PassphraseCheck(title, action));
  return ok == true && app.unlocked;
}

/// Turns fingerprint unlock on or off, and says so when it can't.
Future<void> switchBiometric(BuildContext context, bool on) async {
  final app = App.i;
  try {
    if (on && !await app.secure.biometricsAvailable()) {
      if (context.mounted) toast(context, 'No biometrics are set up on this device.');
      return;
    }
    await app.setBiometric(on);
  } catch (_) {
    if (context.mounted) toast(context, 'Could not turn on biometric unlock.');
  }
}

/// After the passphrase, when fingerprint unlock had switched itself off:
/// says why and offers to turn it on again. Asked once.
Future<void> offerBiometricAgain(BuildContext context) async {
  final why = App.i.biometricLost;
  if (why == null) return;
  App.i.dismissBiometricLost();
  final yes = await confirm(
    context,
    'Turn fingerprint unlock on again?',
    '${why == BioRead.changed ? 'It went off because the fingerprints on this phone changed.' : 'It went off because this phone no longer has its key.'} '
        'Your hosts and keys are untouched.',
    action: 'Turn on',
  );
  if (yes && context.mounted) await switchBiometric(context, true);
}

class _PassphraseCheck extends StatefulWidget {
  final String title, action;
  const _PassphraseCheck(this.title, this.action);
  @override
  State<_PassphraseCheck> createState() => _PassphraseCheckState();
}

class _PassphraseCheckState extends State<_PassphraseCheck> {
  final pass = TextEditingController();
  final focus = FocusNode();
  bool hidden = true, busy = false, wrong = false;

  @override
  void dispose() {
    pass.dispose();
    focus.dispose();
    super.dispose();
  }

  Future<void> _check() async {
    if (busy || pass.text.isEmpty) return;
    setState(() => busy = true);
    final ok = await App.i.checkPassphrase(pass.text);
    // Locking closes this dialog, perhaps while the check was running. Then
    // the answer no longer counts, and there is nothing left to close.
    if (!mounted || !App.i.unlocked || !(ModalRoute.of(context)?.isCurrent ?? false)) return;
    if (ok) return Navigator.pop(context, true);
    pass.clear();
    setState(() {
      busy = false;
      wrong = true;
    });
    // On a PC, clicking the button took the keyboard away from the field.
    focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(widget.title),
        content: TextField(
          controller: pass,
          focusNode: focus,
          autofocus: true,
          readOnly: busy,
          obscureText: hidden,
          autocorrect: false,
          enableSuggestions: false,
          onSubmitted: (_) => _check(),
          decoration: InputDecoration(
            labelText: 'Master passphrase',
            errorText: wrong ? 'That passphrase is wrong.' : null,
            suffixIcon: IconButton(
                tooltip: hidden ? 'Show' : 'Hide',
                icon: Icon(hidden ? Icons.visibility : Icons.visibility_off),
                onPressed: () => setState(() => hidden = !hidden)),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: busy ? null : _check, child: Text(busy ? 'Checking…' : widget.action)),
        ],
      );
}

/// Asks for one line of text. Returns null if cancelled.
Future<String?> askText(BuildContext context, String title,
    {String? label, String? body, bool secret = false, String initial = '', String action = 'OK'}) {
  final ctl = TextEditingController(text: initial);
  var hidden = secret;
  return showDialog<String>(
    context: context,
    builder: (c) => StatefulBuilder(
      builder: (c, setState) => AlertDialog(
        title: Text(title),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (body != null) Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(body)),
          TextField(
            controller: ctl,
            autofocus: true,
            obscureText: hidden,
            autocorrect: !secret,
            enableSuggestions: !secret,
            decoration: InputDecoration(
              labelText: label,
              suffixIcon: secret
                  ? IconButton(
                      tooltip: hidden ? 'Show' : 'Hide',
                      icon: Icon(hidden ? Icons.visibility : Icons.visibility_off),
                      onPressed: () => setState(() => hidden = !hidden))
                  : null,
            ),
            onSubmitted: (v) => Navigator.pop(c, v),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(c, ctl.text), child: Text(action)),
        ],
      ),
    ),
  );
}

/// Shows the questions an SSH connection needs answered.
class DialogPrompts implements SshPrompts {
  final GlobalKey<NavigatorState> nav;
  DialogPrompts(this.nav);

  BuildContext? get _ctx => nav.currentContext;

  @override
  Future<bool> confirmHostKey(HostKeyQuestion q) async {
    final ctx = _ctx;
    if (ctx == null) return false;
    final r = await showDialog<bool>(
      context: ctx,
      barrierDismissible: false,
      builder: (c) {
        final scheme = Theme.of(c).colorScheme;
        Widget fp(String label, String value, Color color) => Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(label, style: Theme.of(c).textTheme.labelMedium?.copyWith(color: scheme.onSurfaceVariant)),
                const SizedBox(height: 4),
                SelectableText(value, style: TextStyle(fontFamily: mono, fontSize: 13, color: color)),
              ]),
            );
        if (!q.changed) {
          return AlertDialog(
            icon: Icon(Icons.fingerprint, color: scheme.secondary),
            title: const Text('Trust this host?'),
            content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('First connection to ${q.host}:${q.port}. Check the fingerprint against the server if you can.'),
              fp('${q.keyType} fingerprint', q.fingerprint, scheme.onSurface),
            ]),
            actions: [
              TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
              FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Trust and connect')),
            ],
          );
        }
        return AlertDialog(
          icon: Icon(Icons.gpp_bad, color: scheme.error, size: 36),
          title: const Text('Host key has changed'),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('${q.host}:${q.port} is presenting a different key than the one you trusted. '
                'Unless you reinstalled this server or changed its keys, someone may be intercepting the connection.'),
            fp('Trusted', q.previousFingerprint!, scheme.onSurfaceVariant),
            fp('Presented now', q.fingerprint, scheme.error),
          ]),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(c, true),
                child: Text('Replace key and connect', style: TextStyle(color: scheme.error))),
            FilledButton(autofocus: true, onPressed: () => Navigator.pop(c, false), child: const Text('Do not connect')),
          ],
        );
      },
    );
    return r ?? false;
  }

  @override
  Future<String?> password(String label, {required bool retry}) async {
    final ctx = _ctx;
    if (ctx == null) return null;
    return askText(ctx, 'Password for $label',
        label: 'Password', secret: true, action: 'Connect',
        body: retry ? 'That password was not accepted. Try again.' : null);
  }

  @override
  Future<List<String>?> keyboardInteractive(String label, String instruction, List<InteractivePrompt> prompts) async {
    final ctx = _ctx;
    if (ctx == null) return null;
    final ctls = [for (final _ in prompts) TextEditingController()];
    return showDialog<List<String>>(
      context: ctx,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        title: Text('Sign in to $label'),
        content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (instruction.trim().isNotEmpty) Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(instruction)),
          for (var i = 0; i < prompts.length; i++) ...[
            // Some servers list the choices (push, call, text) above the
            // question itself.
            if (prompts[i].text.trim().contains('\n'))
              Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(prompts[i].text.trim().split('\n').sublist(0, prompts[i].text.trim().split('\n').length - 1).join('\n').trim())),
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: TextField(
                controller: ctls[i],
                autofocus: i == 0,
                obscureText: !prompts[i].echo,
                decoration: InputDecoration(labelText: prompts[i].text.trim().split('\n').last.trim().replaceAll(RegExp(r':$'), '')),
              ),
            ),
          ],
        ])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(c, [for (final t in ctls) t.text]), child: const Text('Continue')),
        ],
      ),
    );
  }
}
