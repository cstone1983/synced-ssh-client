import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:sshsync_core/sshsync_core.dart';

import '../services.dart';
import 'dialogs.dart';
import 'hosts.dart';
import 'settings.dart';
import 'sync.dart';
import 'terminal.dart';
import 'update.dart';
import 'vault.dart';
import 'vpn.dart';

/// Adaptive frame: bottom navigation on phones, sidebar + tabs on wide
/// windows.
class AppShell extends StatefulWidget {
  const AppShell({super.key});
  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  // narrow: Hosts, Sessions, Vault, Sync. wide: 0 terminals, 2 vault, 3 sync, 4 settings
  //
  // Locking replaces this screen with the unlock screen, so the tab is kept
  // outside the state: after unlocking you land where you were, usually the
  // session you were typing in, not back on Hosts.
  static int _remembered = 0;
  int _index = _remembered;
  int get index => _index;
  set index(int v) => _index = _remembered = v;
  final quickFocus = FocusNode();
  final _sessions = GlobalKey<SessionsViewState>();

  App get app => App.i;

  @override
  void initState() {
    super.initState();
    if (!Platform.isAndroid) HardwareKeyboard.instance.addHandler(_shortcut);
    if (Platform.isWindows) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) checkForUpdatesOnStart(context);
      });
    }
    // Nothing to go back to: the sessions closed while locked.
    if (app.sessions.sessions.isEmpty && index == 1) index = 0;
    if (app.biometricLost != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) offerBiometricAgain(context);
      });
    }
    final n = app.interruptedSessions;
    if (n > 0) {
      app.interruptedSessions = 0;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          duration: const Duration(seconds: 10),
          content: Text(Platform.isAndroid
              ? 'Android stopped the app while $n SSH session${n == 1 ? ' was' : 's were'} open. '
                  'Allowing unrestricted battery use in Settings makes this less likely.'
              : 'The app closed while $n SSH session${n == 1 ? ' was' : 's were'} open.'),
        ));
      });
    }
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_shortcut);
    quickFocus.dispose();
    super.dispose();
  }

  void _quickConnect() {
    if (index != 0) setState(() => index = 0);
    quickFocus.requestFocus();
  }

  void _showSessions() {
    setState(() => index = MediaQuery.sizeOf(context).width >= 900 ? 0 : 1);
    focusCurrentTerminal();
  }

  /// Desktop: the session shortcuts work wherever the keyboard is. In a
  /// terminal, the terminal handles them itself (all but locking).
  bool _shortcut(KeyEvent e) {
    if (e is! KeyDownEvent || !mounted || !(ModalRoute.of(context)?.isCurrent ?? false)) return false;
    final hk = HardwareKeyboard.instance;
    if (!hk.isControlPressed || hk.isAltPressed) return false;
    final k = e.logicalKey;
    if (hk.isShiftPressed && k == LogicalKeyboardKey.keyL) {
      app.lock();
      return true;
    }
    if (terminalHasFocus) return false;
    if (hk.isShiftPressed && k == LogicalKeyboardKey.keyT) {
      _quickConnect();
      return true;
    }
    if (app.sessions.sessions.isEmpty) return false;
    if (k == LogicalKeyboardKey.tab) {
      _showSessions();
      _sessions.currentState?.step(hk.isShiftPressed ? -1 : 1);
      return true;
    }
    if (hk.isShiftPressed && k == LogicalKeyboardKey.keyW) {
      _sessions.currentState?.closeCurrent();
      return true;
    }
    return false;
  }

  void _newHost() => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => const HostEditor()));

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: app,
        builder: (context, _) => LayoutBuilder(builder: (context, box) => box.maxWidth >= 900 ? _wide(context) : _narrow(context)),
      );

  Widget _badge(Widget icon, int n) => n == 0 ? icon : Badge(label: Text('$n'), child: icon);

  Widget _narrow(BuildContext context) {
    final i = index.clamp(0, 3);
    final active = app.sessions.sessions.length;
    final attention = app.conflicts.length;
    return Scaffold(
      appBar: i == 0
          ? AppBar(title: const Text('Hosts'), actions: [
              const VpnButton(),
              const SizedBox(width: 4),
              IconButton(tooltip: 'Lock now', icon: const Icon(Icons.lock_outline), onPressed: app.lock),
              IconButton(
                  tooltip: 'Settings',
                  icon: const Icon(Icons.settings_outlined),
                  onPressed: () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => const SettingsScreen()))),
            ])
          : null,
      floatingActionButton: i == 0 ? FloatingActionButton(tooltip: 'New host', onPressed: _newHost, child: const Icon(Icons.add)) : null,
      body: SafeArea(
        top: i == 1,
        bottom: false,
        child: IndexedStack(index: i, children: [
          HostsPane(quickFocus: quickFocus, onConnected: _showSessions),
          SessionsView(key: _sessions, wide: false, onNewTab: _quickConnect),
          const VaultScreen(),
          const SyncScreen(),
        ]),
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: i,
        onDestinationSelected: (v) => setState(() => index = v),
        destinations: [
          NavigationDestination(
              icon: _badge(const Icon(Icons.dns_outlined), app.sync.suggestions.length), selectedIcon: const Icon(Icons.dns), label: 'Hosts'),
          NavigationDestination(icon: _badge(const Icon(Icons.terminal), active), label: 'Sessions'),
          const NavigationDestination(icon: Icon(Icons.key_outlined), selectedIcon: Icon(Icons.key), label: 'Vault'),
          NavigationDestination(icon: _badge(const Icon(Icons.sync), attention), label: 'Sync'),
        ],
      ),
    );
  }

  Widget _wide(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final i = (index == 1) ? 0 : index;
    final phase = app.sync.status?.phase;
    Widget rail(int target, IconData icon, String tip, {int badge = 0, VoidCallback? onTap}) => Tooltip(
          message: tip,
          child: InkWell(
            onTap: onTap ?? () => setState(() => index = target),
            child: Container(
              width: 56,
              height: 52,
              decoration: BoxDecoration(border: Border(left: BorderSide(color: onTap == null && i == target ? scheme.primary : Colors.transparent, width: 3))),
              child: Center(child: _badge(Icon(icon, color: onTap == null && i == target ? scheme.primary : scheme.onSurfaceVariant), badge)),
            ),
          ),
        );
    return Scaffold(
      body: SafeArea(
        child: Row(children: [
          Material(
            color: scheme.surface,
            child: Column(children: [
              const SizedBox(height: 8),
              rail(0, Icons.terminal, 'Terminals', badge: app.sessions.sessions.length),
              rail(2, Icons.key_outlined, 'Vault'),
              rail(3, phase == SyncPhase.offline || phase == SyncPhase.error ? Icons.sync_problem : Icons.sync, 'Sync', badge: app.conflicts.length),
              const Spacer(),
              rail(4, Icons.settings_outlined, 'Settings'),
              rail(-1, Icons.lock_outline, 'Lock now', onTap: app.lock),
              const SizedBox(height: 8),
            ]),
          ),
          VerticalDivider(width: 1, color: scheme.outlineVariant),
          SizedBox(
            width: 340,
            child: Column(children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 12, 0),
                child: Row(children: [
                  Expanded(child: Text('Hosts', style: Theme.of(context).textTheme.titleMedium)),
                  const VpnButton(),
                ]),
              ),
              Expanded(child: HostsPane(quickFocus: quickFocus, onConnected: _showSessions)),
              Padding(
                padding: const EdgeInsets.all(12),
                child: SizedBox(width: double.infinity, child: OutlinedButton.icon(onPressed: _newHost, icon: const Icon(Icons.add), label: const Text('New host'))),
              ),
            ]),
          ),
          VerticalDivider(width: 1, color: scheme.outlineVariant),
          Expanded(
            child: IndexedStack(index: switch (i) { 2 => 1, 3 => 2, 4 => 3, _ => 0 }, children: [
              SessionsView(key: _sessions, wide: true, onNewTab: _quickConnect),
              const VaultScreen(),
              const SyncScreen(),
              const SettingsScreen(),
            ]),
          ),
        ]),
      ),
    );
  }
}
