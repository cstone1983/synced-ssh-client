import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';

import 'platform.dart';
import 'services.dart';
import 'theme.dart';
import 'ui/dialogs.dart';
import 'ui/onboarding.dart';
import 'ui/shell.dart';

final navKey = GlobalKey<NavigatorState>();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await App.start(DialogPrompts(navKey));
  Native.listen();
  runApp(const SshSyncApp());
}

class SshSyncApp extends StatefulWidget {
  const SshSyncApp({super.key});
  @override
  State<SshSyncApp> createState() => _SshSyncAppState();
}

class _SshSyncAppState extends State<SshSyncApp> with WidgetsBindingObserver {
  final app = App.i;
  DateTime? _leftAt;
  Timer? _lockTimer;
  Timer? _idleTimer;
  bool _wasUnlocked = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    app.addListener(_changed);
    _wasUnlocked = app.unlocked;
    _applySecure();
    if (Platform.isWindows) {
      // Windows: also lock when the PC locks, and after the auto-lock time
      // with no keyboard or mouse input, even with the window in front.
      Native.onSessionLocked = () {
        if (app.setting<int>('auto_lock_minutes') > 0) app.lock();
      };
      _idleTimer = Timer.periodic(const Duration(seconds: 20), (_) => _checkIdle());
    }
  }

  bool _askingToClose = false;

  /// Desktop: the window's close button, Alt+F4 or the taskbar. Closing ends
  /// every SSH session, so ask first when any is open, and end them cleanly
  /// so the next start doesn't report them as cut off.
  @override
  Future<AppExitResponse> didRequestAppExit() async {
    final open = app.sessions.activeCount;
    if (open > 0) {
      if (_askingToClose) return AppExitResponse.cancel;
      final context = navKey.currentContext;
      if (context != null) {
        _askingToClose = true;
        final ok = await confirm(
          context,
          'Close SSH Sync?',
          open == 1 ? '1 SSH session is open and will be disconnected.' : '$open SSH sessions are open and will be disconnected.',
          action: 'Close',
        );
        _askingToClose = false;
        if (!ok) return AppExitResponse.cancel;
      }
    }
    app.sessions.closeAll();
    app.store.kvSet('open_sessions', '0');
    await Native.clearCopiedSecret();
    return AppExitResponse.exit;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    app.removeListener(_changed);
    _idleTimer?.cancel();
    Native.onSessionLocked = null;
    super.dispose();
  }

  Future<void> _checkIdle() async {
    final minutes = app.setting<int>('auto_lock_minutes');
    if (minutes <= 0 || !app.unlocked) return;
    final idle = await Native.idleSeconds();
    if (idle != null && idle >= minutes * 60) app.lock();
  }

  void _changed() {
    if (_wasUnlocked && !app.unlocked) {
      // Drop every screen that might be showing secrets.
      navKey.currentState?.popUntil((r) => r.isFirst);
    }
    _wasUnlocked = app.unlocked;
    _applySecure();
    setState(() {});
  }

  bool? _darkTitle;

  void _applySecure() {
    Native.setSecure(blockScreenshots(app));
    final dark = app.setting<String>('theme') != 'light';
    if (dark != _darkTitle) {
      _darkTitle = dark;
      Native.setDarkTitleBar(dark);
    }
  }

  /// Auto-lock: after the configured time away from the app, wipe the key.
  /// On Android "away" is backgrounded; on desktop it is minimised/hidden
  /// (idle time and the Windows lock screen are handled above).
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final minutes = app.setting<int>('auto_lock_minutes');
    final away = Platform.isAndroid
        ? state != AppLifecycleState.resumed
        : (state == AppLifecycleState.hidden || state == AppLifecycleState.paused);
    if (away) {
      _leftAt ??= DateTime.now();
      if (minutes > 0) {
        _lockTimer ??= Timer(Duration(minutes: minutes), app.lock);
      }
    } else if (state == AppLifecycleState.resumed) {
      _lockTimer?.cancel();
      _lockTimer = null;
      final left = _leftAt;
      _leftAt = null;
      if (minutes > 0 &&
          left != null &&
          DateTime.now().difference(left) >= Duration(minutes: minutes)) {
        app.lock();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final dark = app.setting<String>('theme') != 'light';
    return MaterialApp(
      title: 'SSH Sync',
      debugShowCheckedModeBanner: false,
      navigatorKey: navKey,
      theme: appTheme(dark),
      home: !app.hasVault
          ? const OnboardingScreen()
          : !app.unlocked
              ? const UnlockScreen()
              : const AppShell(),
    );
  }
}

/// Whether Android should block screenshots and screen recording (and blank
/// the app in the recents view): only when "Block screenshots everywhere" is
/// on in Settings. It used to be on for the vault, credential and add-device
/// screens too, but those stay built in the background tabs, so it ended up
/// on across the whole app and stopped any screen recording.
bool blockScreenshots(App app) => app.setting<bool>('secure_everywhere');
