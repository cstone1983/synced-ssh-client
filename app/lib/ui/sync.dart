import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:sshsync_core/sshsync_core.dart';

import '../drive_auth.dart';
import '../platform.dart';
import '../services.dart';
import '../theme.dart';
import 'dialogs.dart';
import 'hosts.dart';
import 'onboarding.dart';
import 'pro.dart';

const _typeNames = {
  'host': 'Host',
  'credential': 'Credential',
  'group': 'Group',
  'known_host': 'Trusted host key',
  'setting': 'Setting',
  'conflict': 'Conflict note',
  'vpn': 'VPN setup',
};

class SyncScreen extends StatefulWidget {
  const SyncScreen({super.key});
  @override
  State<SyncScreen> createState() => _SyncScreenState();
}

class _SyncScreenState extends State<SyncScreen> {
  Future<List<DeviceInfo>>? devices;

  /// The list on screen is a failure.
  bool _devicesFailed = false;

  /// The last sync that worked, as far as this screen has looked.
  int? _seenSync;

  App get app => App.i;
  SyncService get sync => app.sync;

  void _loadDevices() {
    if (sync.api == null) return;
    // The list shows a failure itself, if it is still on screen by then.
    final list = sync.api!.devices();
    _devicesFailed = false;
    list.then<void>((_) {}, onError: (Object _) {
      if (identical(devices, list)) _devicesFailed = true;
    });
    // A block body: setState must not be handed a closure that returns
    // the Future, or the list is never redrawn.
    setState(() {
      devices = list;
    });
  }

  /// This screen lives as long as the vault is open, so a list that failed
  /// is asked for again once a sync shows that the server can be reached.
  void _retryDevices() {
    final st = sync.status;
    if (!app.unlocked || st?.phase != SyncPhase.idle || st!.lastSuccessMs == _seenSync) return;
    _seenSync = st.lastSuccessMs;
    if (devices == null || _devicesFailed) _loadDevices();
  }

  @override
  void initState() {
    super.initState();
    _seenSync = sync.status?.lastSuccessMs;
    _loadDevices();
    app.addListener(_retryDevices);
  }

  @override
  void dispose() {
    app.removeListener(_retryDevices);
    super.dispose();
  }

  String _recordName(String id) {
    final r = app.store.get(id);
    if (r == null) return 'deleted item';
    return r.str('nickname', r.str('label', r.str('name', r.str('host', r.str('key', r.type)))));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: app,
        builder: (context, _) {
          final scheme = Theme.of(context).colorScheme;
          final st = sync.status;
          final conflicts = app.conflicts;
          final pending = app.store.pendingSummary().where((p) => p.type != 'conflict' || !p.deleted).toList();
          Widget section(String s) => Padding(
              padding: const EdgeInsets.fromLTRB(4, 22, 4, 8),
              child: Text(s.toUpperCase(), style: Theme.of(context).textTheme.labelMedium?.copyWith(color: scheme.onSurfaceVariant, letterSpacing: 0.8)));

          // Connected on Windows without Pro: this PC watches the vault for a
          // purchase made on the phone.
          final waiting = sync.waitingForPro;
          final locked = !sync.connectable;
          final hadPro = app.pro.entitlement.pro;
          final (IconData icon, Color color, String title) = waiting && (st?.phase == SyncPhase.idle || st?.phase == SyncPhase.syncing || st == null)
              ? (Icons.workspace_premium_outlined, scheme.secondary, hadPro ? 'Sync is paused' : 'Connected, waiting for Pro')
              : locked
              ? (Icons.workspace_premium_outlined, scheme.secondary, sync.configured ? 'Sync is paused' : 'Sync is part of SSH Sync Pro')
              : !sync.configured
              ? (Icons.cloud_off, scheme.onSurfaceVariant, 'Sync is off')
              : switch (st?.phase) {
                  SyncPhase.syncing => (Icons.sync, scheme.secondary, 'Syncing…'),
                  SyncPhase.offline => (Icons.cloud_off, scheme.tertiary, 'Offline'),
                  SyncPhase.error => (Icons.error_outline, scheme.error, 'Sync problem'),
                  SyncPhase.revoked => (Icons.block, scheme.error, 'This device was revoked'),
                  _ => (Icons.cloud_done, scheme.primary, 'Up to date'),
                };

          return Scaffold(
            appBar: AppBar(title: const Text('Sync'), actions: [
              if (sync.configured && !locked && !waiting)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: FilledButton.tonalIcon(
                    icon: const Icon(Icons.sync, size: 18),
                    label: const Text('Sync now'),
                    onPressed: st?.phase == SyncPhase.syncing
                        ? null
                        : () async {
                            await sync.syncNow();
                            _loadDevices();
                          },
                  ),
                ),
            ]),
            body: ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 40), children: [
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 640),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Row(children: [
                            Icon(icon, color: color),
                            const SizedBox(width: 10),
                            Text(title, style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
                          ]),
                          const SizedBox(height: 10),
                          if (locked)
                            Text(sync.configured
                                ? 'SSH Sync Pro is no longer active for this Google account, so this device has stopped syncing. '
                                    'Everything stays on this device, and sync picks up where it left off when Pro is back.'
                                : 'Keep your phone, tablet and PC in step through your own Google Drive or a server you run. '
                                    'Everything is encrypted on the device first; Drive and the server only ever store ciphertext.')
                          else if (waiting) ...[
                            Text(hadPro
                                ? 'Your phone last confirmed SSH Sync Pro ${timeAgo(app.pro.entitlement.checkedAt?.millisecondsSinceEpoch)}. '
                                    'Open SSH Sync on your phone and let it sync, and this PC carries on by itself. Everything stays on this PC meanwhile.'
                                : 'Get SSH Sync Pro in the Android app, then connect the phone to the same ${sync.isDrive ? 'Google Drive' : 'server'} with "Add device". '
                                    'Sync starts here by itself within a couple of minutes.'),
                            if (st?.error != null && st?.phase != SyncPhase.idle)
                              Padding(padding: const EdgeInsets.only(top: 6), child: Text(st!.error!, style: TextStyle(color: color))),
                          ] else if (!sync.configured) ...[
                            Text(sync.driveAvailable
                                ? 'Everything works without it. Sync through your own Google Drive, or a server you run, to keep your devices in step. '
                                    'Only encrypted data ever leaves this device.'
                                : 'Everything works without it. Connect a server you run to keep your devices in step. '
                                    'Your vault is encrypted before it leaves this device.'),
                            if (!sync.allowed)
                              const Padding(
                                  padding: EdgeInsets.only(top: 8),
                                  child: Text('Sync is part of SSH Sync Pro, which you get in the Android app. It covers this PC too. '
                                      'Connect this PC now or later; it starts syncing once your phone has Pro.')),
                          ] else ...[
                            if (sync.isDrive)
                              const Text('Google Drive (a hidden app folder only SSH Sync can see)')
                            else
                              SelectableText(sync.url ?? '', style: const TextStyle(fontFamily: mono, fontSize: 13)),
                            const SizedBox(height: 4),
                            Text('Last successful sync: ${timeAgo(st?.lastSuccessMs)}', style: TextStyle(color: scheme.onSurfaceVariant)),
                            if (st?.error != null && st?.phase != SyncPhase.idle)
                              Padding(padding: const EdgeInsets.only(top: 6), child: Text(st!.error!, style: TextStyle(color: color))),
                            if (st?.phase == SyncPhase.offline)
                              Padding(
                                  padding: const EdgeInsets.only(top: 6),
                                  child: Text(
                                      'Keep working. Changes are saved here and sent when ${sync.isDrive ? 'Google Drive' : 'the server'} is reachable.',
                                      style: TextStyle(color: scheme.onSurfaceVariant))),
                          ],
                          if (sync.insecureLan) ...[
                            const SizedBox(height: 12),
                            const WarningBox('Syncing over plain HTTP. Your vault stays encrypted, but the device token is sent in the clear.'),
                          ],
                          if (st?.clockWarning ?? false) ...[
                            const SizedBox(height: 12),
                            WarningBox('This device\'s clock is ${(st!.clockSkewMs!.abs() / 60000).round()} minutes off the server\'s. '
                                'Fix the clock so "latest change wins" stays accurate.'),
                          ],
                          if ((st?.unreadable ?? 0) > 0) ...[
                            const SizedBox(height: 12),
                            WarningBox('${st!.unreadable} item(s) on the server could not be decrypted with this vault and were skipped.'),
                          ],
                          if (st?.keyslotUnreadable ?? false) ...[
                            const SizedBox(height: 12),
                            const WarningBox('The server\'s copy of the vault keyslot could not be opened with this device\'s sync key. '
                                'Hosts and keys still sync, but passphrase changes will not reach or leave this device, and new devices cannot join, until it is replaced.'),
                          ],
                          if (st?.serverRestoredMs != null &&
                              DateTime.now().millisecondsSinceEpoch - st!.serverRestoredMs! < const Duration(days: 7).inMilliseconds) ...[
                            const SizedBox(height: 12),
                            const WarningBox('The server went back to an older copy, probably restored from a backup. '
                                'This device read everything again and sent back the changes the server had lost.'),
                          ],
                          if (st?.phase == SyncPhase.revoked) ...[
                            const SizedBox(height: 12),
                            const WarningBox('Another device revoked this one. Local data is untouched. Disconnect, then enroll again or erase this device in Settings.'),
                          ],
                          if (st?.errorCode == 'cloud_reset') ...[
                            const SizedBox(height: 12),
                            const WarningBox('The SSH Sync data in Google Drive was deleted, from another device or in Drive\'s settings. '
                                'Everything is still on this device. Upload it again to start syncing, or disconnect.'),
                          ],
                          const SizedBox(height: 14),
                          Wrap(spacing: 8, runSpacing: 8, children: [
                            if (waiting && st?.phase != SyncPhase.revoked)
                              FilledButton.icon(
                                icon: const Icon(Icons.refresh, size: 18),
                                label: const Text('Check now'),
                                onPressed: st?.phase == SyncPhase.syncing
                                    ? null
                                    : () async {
                                        await sync.syncNow();
                                        _loadDevices();
                                        if (context.mounted && sync.waitingForPro) toast(context, 'No Pro in this vault yet.');
                                      },
                              ),
                            if (!sync.allowed)
                              (locked ? FilledButton.icon : OutlinedButton.icon)(
                                icon: const Icon(Icons.workspace_premium_outlined),
                                label: const Text('See Pro'),
                                onPressed: () => Navigator.push(
                                    context, MaterialPageRoute<void>(builder: (_) => const ProScreen(reason: ProFeature.sync))),
                              ),
                            if (!sync.configured && !locked) ...[
                              if (sync.driveAvailable)
                                FilledButton.icon(
                                  icon: const Icon(Icons.add_to_drive),
                                  label: const Text('Use Google Drive'),
                                  onPressed: () async {
                                    await Navigator.push(
                                        context, MaterialPageRoute<void>(builder: (_) => const JoinScreen(firstRun: false, drive: true)));
                                    _loadDevices();
                                  },
                                ),
                              (sync.driveAvailable ? OutlinedButton.icon : FilledButton.icon)(
                                icon: const Icon(Icons.link),
                                label: const Text('Connect to server'),
                                onPressed: () async {
                                  await Navigator.push(context, MaterialPageRoute<void>(builder: (_) => const JoinScreen(firstRun: false)));
                                  _loadDevices();
                                },
                              ),
                              const ServerGuideLink(),
                            ] else if (sync.configured) ...[
                              if (!locked && st?.errorCode == 'cloud_reset')
                                FilledButton.icon(
                                  icon: const Icon(Icons.cloud_upload_outlined),
                                  label: const Text('Upload again'),
                                  onPressed: () async {
                                    await sync.uploadAgain();
                                    _loadDevices();
                                  },
                                ),
                              if (!locked && sync.isDrive && (st?.errorCode == 'drive_signin' || st?.errorCode == 'drive_access'))
                                FilledButton.icon(
                                  icon: const Icon(Icons.login),
                                  label: const Text('Sign in to Google'),
                                  onPressed: () async {
                                    try {
                                      await sync.signInToDriveAgain();
                                    } on DriveSignInException catch (e) {
                                      if (context.mounted) toast(context, e.message);
                                    }
                                    _loadDevices();
                                  },
                                ),
                              if (!locked && st?.phase != SyncPhase.revoked && st?.errorCode != 'cloud_reset')
                                FilledButton.icon(
                                  icon: const Icon(Icons.qr_code_2),
                                  label: const Text('Add device'),
                                  onPressed: () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => const InviteScreen())),
                                ),
                              OutlinedButton(
                                onPressed: () async {
                                  if (await confirm(
                                      context,
                                      sync.isDrive ? 'Stop syncing with Google Drive?' : 'Disconnect from server?',
                                      sync.isDrive
                                          ? 'This device stops syncing, is marked as removed, and signs out of Google here. '
                                              'Your data stays on this device and in Drive for your other devices.'
                                          : 'This device stops syncing and is removed from the server\'s device list. Your data stays on this device.',
                                      action: 'Disconnect')) {
                                    await sync.disconnect();
                                    setState(() => devices = null);
                                  }
                                },
                                child: const Text('Disconnect'),
                              ),
                            ],
                          ]),
                        ]),
                      ),
                    ),
                    if (conflicts.isNotEmpty) ...[
                      section('Conflicts to review (${conflicts.length})'),
                      for (final c in conflicts) _ConflictCard(c, _recordName),
                    ],
                    if (sync.configured || pending.isNotEmpty) ...[
                      section('Waiting to upload (${pending.length})'),
                      if (pending.isEmpty)
                        Padding(padding: const EdgeInsets.symmetric(horizontal: 4), child: Text('Nothing pending.', style: TextStyle(color: scheme.onSurfaceVariant)))
                      else
                        Card(
                          child: Column(children: [
                            for (final p in pending.take(50))
                              ListTile(
                                dense: true,
                                leading: Icon(p.deleted ? Icons.delete_outline : Icons.edit_outlined, size: 20),
                                title: Text('${_typeNames[p.type] ?? p.type}: ${p.deleted ? 'deleted' : _recordName(p.id)}'),
                                subtitle: p.deleted || p.fields.isEmpty ? null : Text(p.fields.join(', '), style: const TextStyle(fontFamily: mono, fontSize: 11)),
                              ),
                            if (pending.length > 50) Padding(padding: const EdgeInsets.all(8), child: Text('and ${pending.length - 50} more')),
                          ]),
                        ),
                      if (!sync.configured && pending.isNotEmpty)
                        Padding(
                            padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
                            child: Text('These are sent once you connect a server.', style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 12))),
                    ],
                    if (sync.configured) ...[
                      section('Devices'),
                      FutureBuilder<List<DeviceInfo>>(
                        future: devices,
                        builder: (context, snap) {
                          if (snap.connectionState != ConnectionState.done) {
                            return const Padding(padding: EdgeInsets.all(16), child: Center(child: CircularProgressIndicator()));
                          }
                          if (snap.hasError || snap.data == null) {
                            return Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 4),
                              child: Row(children: [
                                Expanded(
                                    child: Text('The device list needs ${sync.isDrive ? 'Google Drive' : 'the server'} to be reachable.',
                                        style: TextStyle(color: scheme.onSurfaceVariant))),
                                TextButton(onPressed: _loadDevices, child: const Text('Retry')),
                              ]),
                            );
                          }
                          return Card(
                            child: Column(children: [
                              for (final d in snap.data!)
                                ListTile(
                                  leading: Icon(d.platform == 'android' ? Icons.smartphone : Icons.computer, color: d.revoked ? scheme.onSurfaceVariant : null),
                                  title: Text('${d.name}${d.current ? '  (this device)' : ''}',
                                      style: TextStyle(decoration: d.revoked ? TextDecoration.lineThrough : null)),
                                  subtitle: Text(d.revoked ? 'Revoked' : 'Last seen ${timeAgo(d.lastSeenAt)}  ·  enrolled ${timeAgo(d.createdAt)}'),
                                  trailing: d.revoked || d.current
                                      ? null
                                      : TextButton(
                                          onPressed: () async {
                                            if (!await confirm(
                                                context,
                                                'Revoke ${d.name}?',
                                                'It can no longer sync. It still holds everything it already synced, including the vault key, '
                                                    'so if it is lost or stolen, change the passwords and keys it had.',
                                                action: 'Revoke',
                                                danger: true)) {
                                              return;
                                            }
                                            try {
                                              await sync.removeDevice(d.id);
                                            } catch (_) {
                                              if (context.mounted) {
                                                toast(context, 'Could not reach ${sync.isDrive ? 'Google Drive' : 'the server'}.');
                                              }
                                            }
                                            _loadDevices();
                                          },
                                          child: Text('Revoke', style: TextStyle(color: scheme.error)),
                                        ),
                                ),
                            ]),
                          );
                        },
                      ),
                      if (sync.isDrive)
                        Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton(
                            onPressed: () async {
                              if (!await confirm(
                                  context,
                                  'Delete SSH Sync data from Google Drive?',
                                  'Removes every SSH Sync file from your Google Drive and stops syncing on this device. '
                                      'Everything stays on this device. Your other devices stop syncing until they upload again or disconnect.',
                                  action: 'Delete',
                                  danger: true)) {
                                return;
                              }
                              try {
                                final n = await sync.deleteDriveData();
                                if (context.mounted) toast(context, 'Deleted $n file(s) from Google Drive.');
                              } catch (_) {
                                if (context.mounted) toast(context, 'Could not reach Google Drive. Nothing was changed here.');
                              }
                              setState(() => devices = null);
                            },
                            child: Text('Delete SSH Sync data from Google Drive', style: TextStyle(color: scheme.error)),
                          ),
                        )
                      else
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton(
                          onPressed: () async {
                            try {
                              // The API saves the new token itself, before
                              // and after the server confirms it.
                              await sync.api!.rotateToken();
                              if (context.mounted) toast(context, 'This device now uses a new token.');
                            } catch (_) {
                              if (context.mounted) toast(context, 'Could not reach the server. Try again when it is reachable.');
                            }
                          },
                          child: const Text('Rotate this device\'s token'),
                        ),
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

class _ConflictCard extends StatelessWidget {
  final Rec c;
  final String Function(String id) nameOf;
  const _ConflictCard(this.c, this.nameOf);

  String _show(Object? v, bool secret) {
    if (v == null || v == '') return '(empty)';
    if (secret) return '•••••••• (hidden)';
    return v is String ? v : '$v';
  }

  @override
  Widget build(BuildContext context) {
    final app = App.i;
    final scheme = Theme.of(context).colorScheme;
    final type = c.str('record_type'), field = c.str('field');
    final secret = RecordType.isSecret(type, field);
    final isDelete = c.str('kind') == 'delete';
    final self = app.store.deviceId;
    String who(String key) => c.str(key) == self ? 'this device' : 'another device';
    final snapshot = (c.fields['snapshot'] as Map?)?.cast<String, dynamic>();
    final style = const TextStyle(fontFamily: mono, fontSize: 13);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Card(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: scheme.tertiary.withValues(alpha: 0.6))),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Icon(Icons.call_split, size: 18, color: scheme.tertiary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                    isDelete
                        ? '${_typeNames[type] ?? type} "${snapshot?['nickname'] ?? snapshot?['label'] ?? snapshot?['name'] ?? ''}" was deleted on one device and edited on another'
                        : '${_typeNames[type] ?? type} "${nameOf(c.str('record_id'))}" — $field changed on two devices',
                    style: const TextStyle(fontWeight: FontWeight.w600)),
              ),
            ]),
            const SizedBox(height: 10),
            if (isDelete)
              const Text('The delete was applied. You can bring the edited version back as a new item.')
            else ...[
              Text('Kept (${who('winning_device')}, ${timeAgo(c.integer('winning_at'))})', style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant)),
              Text(_show(c.fields['winning_value'], secret), style: style),
              const SizedBox(height: 8),
              Text('Replaced (${who('losing_device')}, ${timeAgo(c.integer('losing_at'))})', style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant)),
              Text(_show(c.fields['losing_value'], secret), style: style.copyWith(color: scheme.tertiary)),
            ],
            const SizedBox(height: 12),
            Wrap(spacing: 8, children: [
              if (isDelete)
                OutlinedButton(
                  onPressed: () {
                    if (snapshot != null) app.store.put(type, snapshot);
                    app.store.delete(c.id);
                  },
                  child: const Text('Restore edited version'),
                )
              else
                OutlinedButton(
                  onPressed: () {
                    if (app.store.get(c.str('record_id')) != null) {
                      app.store.update(c.str('record_id'), {field: c.fields['losing_value']});
                    }
                    app.store.delete(c.id);
                  },
                  child: const Text('Use the other value'),
                ),
              FilledButton.tonal(onPressed: () => app.store.delete(c.id), child: Text(isDelete ? 'Keep it deleted' : 'Keep current')),
            ]),
          ]),
        ),
      ),
    );
  }
}

/// Shows the QR and text another device needs to join.
class InviteScreen extends StatefulWidget {
  const InviteScreen({super.key});
  @override
  State<InviteScreen> createState() => _InviteScreenState();
}

class _InviteScreenState extends State<InviteScreen> {
  late final invite = App.i.sync.invite();
  @override
  Widget build(BuildContext context) => Scaffold(
          appBar: AppBar(title: const Text('Add device')),
          body: FutureBuilder(
            future: invite,
            builder: (context, snap) {
              if (snap.connectionState != ConnectionState.done) return const Center(child: CircularProgressIndicator());
              final v = snap.data;
              if (v == null) {
                return const Center(child: Padding(padding: EdgeInsets.all(24), child: Text('The server must be reachable to add a device.')));
              }
              final drive = App.i.sync.isDrive;
              final scheme = Theme.of(context).colorScheme;
              return ListView(padding: const EdgeInsets.all(20), children: [
                Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 440),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                      Text(drive
                          ? 'On the new device choose "I already have a vault on another device", sign in to the same Google account, '
                              'then scan this code or enter the sync key below. You will also need your master passphrase.'
                          : 'On the new device choose "I already have a vault on another device", then scan this code '
                              'or enter the three values below. You will also need your master passphrase.'),
                      const SizedBox(height: 16),
                      Center(
                        child: Container(
                          color: Colors.white,
                          padding: const EdgeInsets.all(12),
                          child: QrImageView(data: v.payload, size: 260, backgroundColor: Colors.white),
                        ),
                      ),
                      const SizedBox(height: 16),
                      WarningBox(drive
                          ? 'This contains your sync key. Show it only to your own devices.'
                          : 'This contains your sync key. Show it only to your own devices. The code works once and expires in 10 minutes.'),
                      const SizedBox(height: 16),
                      if (!drive) ...[
                        _kv(context, 'Server', App.i.sync.url ?? ''),
                        _kv(context, 'One-time code', v.code),
                      ],
                      _kv(context, 'Sync key', v.syncKey),
                      const SizedBox(height: 12),
                      OutlinedButton.icon(
                        icon: const Icon(Icons.copy),
                        label: const Text('Copy enrollment text'),
                        onPressed: () {
                          Native.copySecret(v.payload);
                          toast(context, 'Copied. The clipboard is cleared in 30 seconds.');
                        },
                      ),
                      const SizedBox(height: 8),
                      Text('Keep a copy of the sync key with your backup: without it, a new device cannot join.',
                          style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 12)),
                    ]),
                  ),
                ),
              ]);
            },
          ),
        );

  Widget _kv(BuildContext context, String k, String v) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(k, style: Theme.of(context).textTheme.labelMedium?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant)),
          Row(children: [
            Expanded(child: SelectableText(v, style: const TextStyle(fontFamily: mono, fontSize: 13))),
            IconButton(
                tooltip: 'Copy $k',
                icon: const Icon(Icons.copy, size: 18),
                onPressed: () {
                  k == 'Server' ? Clipboard.setData(ClipboardData(text: v)) : Native.copySecret(v);
                  toast(context, '$k copied');
                }),
          ]),
        ]),
      );
}
