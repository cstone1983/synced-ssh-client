import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:local_auth/local_auth.dart';

/// Small native helpers. Android: screenshots and the clipboard. Windows:
/// idle time, the Windows lock screen, the clipboard, RSA keys and the title
/// bar (app/windows/runner).
class Native {
  static const _ch = MethodChannel('sshsync/platform');

  /// Windows: called when the Windows session is locked (Win+L, lid, idle
  /// lock screen).
  static void Function()? onSessionLocked;

  /// Starts listening for calls from the native side. Call once at start.
  static void listen() {
    if (!Platform.isWindows) return;
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'sessionLocked') onSessionLocked?.call();
      if (call.method == 'deadKey') deadKeyPressed();
      return null;
    });
  }

  static DateTime? _deadKey;

  /// Windows: the next key event is a dead key, one that only adds an accent
  /// to the letter after it.
  static void deadKeyPressed() => _deadKey = DateTime.now();

  /// Whether this key event is a dead key. Flutter gives it the accent as its
  /// character, though nothing has been typed yet. The notice comes right
  /// before the event; an old one was for a key some other field took.
  static bool takeDeadKey() {
    final at = _deadKey;
    _deadKey = null;
    return at != null && DateTime.now().difference(at) < const Duration(milliseconds: 200);
  }

  /// Windows: seconds since the last keyboard or mouse input anywhere on
  /// the PC. Null elsewhere or if it cannot be read.
  static Future<int?> idleSeconds() async {
    if (!Platform.isWindows) return null;
    try {
      return await _ch.invokeMethod<int>('idleSeconds');
    } catch (_) {
      return null;
    }
  }

  /// The last value passed to [setSecure], for tests.
  static bool? lastSecure;

  /// FLAG_SECURE: blocks screenshots and screen recording, and hides the app
  /// in the recents view.
  static Future<void> setSecure(bool on) async {
    lastSecure = on;
    if (!Platform.isAndroid) return;
    try {
      await _ch.invokeMethod('setSecure', on);
    } catch (_) {}
  }

  /// Android: keep the app's engine, and so its open SSH sessions, when the
  /// app is swiped out of recents. Off again once no session is open.
  static Future<void> keepEngine(bool on) async {
    if (!Platform.isAndroid) return;
    try {
      await _ch.invokeMethod('keepEngine', on);
    } catch (_) {}
  }

  /// Android: deletes the Keystore key behind fingerprint unlock and what it
  /// sealed, and leaves an empty store ready for a new one (MainActivity).
  static Future<void> forgetBiometricKey() => _ch.invokeMethod('forgetBiometricKey');

  /// Windows: colour the title bar like the app's own theme.
  static Future<void> setDarkTitleBar(bool dark) async {
    if (!Platform.isWindows) return;
    try {
      await _ch.invokeMethod('setDarkTitleBar', dark);
    } catch (_) {}
  }

  /// Android and Windows: an RSA key made by the platform's native crypto, as its
  /// numbers (big-endian): n, e, d, p, q. Null elsewhere or on failure, and
  /// the caller falls back to the slower pure-Dart generator.
  static Future<Map<String, Uint8List>?> generateRsa(int bits) async {
    if (!Platform.isAndroid && !Platform.isWindows) return null;
    try {
      final m = await _ch.invokeMapMethod<String, Uint8List>('generateRsa', bits)
          .timeout(const Duration(minutes: 2));
      return m;
    } catch (_) {
      return null;
    }
  }

  /// Copies a secret. On Android 13+ it is flagged sensitive so the system
  /// does not preview it. Cleared after 30 seconds if still on the clipboard.
  /// On Android the app clears it itself, even from the background, where
  /// it may no longer read the clipboard to check. On Windows it is marked
  /// so clipboard history (Win+V) and cloud clipboard don't keep it.
  static Future<void> copySecret(String text) async {
    if (Platform.isAndroid || Platform.isWindows) {
      try {
        await _ch.invokeMethod('copySensitive', text);
        if (Platform.isAndroid) return;
        _clearLater(text);
        return;
      } catch (_) {}
    }
    await Clipboard.setData(ClipboardData(text: text));
    _clearLater(text);
  }

  /// The secret this app put on the clipboard and has not cleared yet.
  static String? _copied;
  static Timer? _clearTimer;

  static void _clearLater(String text) {
    _copied = text;
    _clearTimer?.cancel();
    _clearTimer = Timer(const Duration(seconds: 30), clearCopiedSecret);
  }

  /// Desktop: takes a copied secret off the clipboard, if it is still there.
  /// Also called when the app closes, since the timer ends with it.
  static Future<void> clearCopiedSecret() async {
    final text = _copied;
    _copied = null;
    _clearTimer?.cancel();
    if (text == null) return;
    try {
      final cur = await Clipboard.getData(Clipboard.kTextPlain);
      if (cur?.text != text) return;
      if (Platform.isWindows) {
        await _ch.invokeMethod('clearClipboard');
      } else {
        await Clipboard.setData(const ClipboardData(text: ''));
      }
    } catch (_) {}
  }
}

/// What came of asking the phone for the vault key behind the fingerprint.
enum BioRead {
  /// The finger was accepted and the key is here.
  ok,

  /// The phone holds no key for this app any more. It cannot come back.
  missing,

  /// The fingerprints on the phone changed, which ends the key for good.
  changed,

  /// The prompt was closed, timed out or refused the finger. Nothing changed.
  cancelled,

  /// Android would not release the key this time. The key is still there:
  /// for instance the Keystore holds it back until the phone has been locked
  /// and unlocked once more.
  failed;

  /// Whether the key is gone for good, so that asking again is no use.
  bool get lost => this == missing || this == changed;
}

/// Secrets that must be available before the vault is unlocked, or that
/// unlock it: kept in the OS keystore (Android Keystore / Windows DPAPI).
class SecureStore {
  static const _plain = FlutterSecureStorage();
  static const _bioKey = 'bio_vault_key';

  // Android: the key is bound to a Keystore key that only a strong biometric
  // can release, and every read shows the system prompt. Without
  // requireBiometricsPerOperation the plugin keeps the unlocked cipher in
  // memory after the first prompt, so later unlocks (after auto-lock) would
  // read the vault key with no prompt at all. Writing (turning it on) asks
  // too. The Keystore key is invalidated when a fingerprint is added.
  //
  // resetOnError and migrateOnAlgorithmChange are on by default, and must
  // stay off here. With them, any "invalid key" answer while the plugin opens
  // this store in a freshly started app, such as the first start after an
  // update, makes it delete the key and carry on with an empty store. Android
  // gives that answer for errors that pass, too ("user not authenticated"
  // until the phone is next unlocked, on Samsung phones above all), so the
  // app lost a good key and switched fingerprint unlock off. Only
  // [readBiometricKey] decides that a key is gone, and only
  // [clearBiometricKey] deletes it.
  static const _bio = FlutterSecureStorage(
    aOptions: AndroidOptions.biometric(
      resetOnError: false,
      migrateOnAlgorithmChange: false,
      enforceBiometrics: true,
      requireBiometricsPerOperation: true,
      biometricType: AndroidBiometricType.strongBiometricOnly,
      storageNamespace: 'sshsync_bio',
      biometricPromptTitle: 'Unlock vault',
      biometricPromptSubtitle: 'Confirm it is you',
    ),
  );

  Future<String?> read(String key) async {
    try {
      return await _plain.read(key: key);
    } catch (_) {
      return null;
    }
  }

  Future<void> write(String key, String? value) async {
    if (value == null) {
      await _plain.delete(key: key);
    } else {
      await _plain.write(key: key, value: value);
    }
  }

  // Windows Hello is off for now: local_auth only asks Hello yes or no, so
  // the vault key would sit in Credential Manager readable by any program
  // running as you. A Hello-bound key (KeyCredentialManager) comes later.
  static bool get biometricsPossible => Platform.isAndroid;

  Future<bool> biometricsAvailable() async {
    if (!biometricsPossible) return false;
    try {
      final auth = LocalAuthentication();
      return await auth.isDeviceSupported() && await auth.canCheckBiometrics;
    } catch (_) {
      return false;
    }
  }

  /// Seals the vault key behind a new Keystore key; asks for the finger once.
  Future<void> storeBiometricKey(String keyBase64) async {
    if (!Platform.isAndroid) throw UnsupportedError('biometric unlock is Android only');
    // A dead key from before (a fingerprint was added) would refuse this too.
    await Native.forgetBiometricKey();
    await orPromptClosed(_bio.write(key: _bioKey, value: keyBase64));
  }

  /// Asks for the finger and reads the key. Never deletes anything. Never
  /// completes when the prompt is closed with its Cancel button, since the
  /// plugin doesn't tell; see [orPromptClosed].
  Future<({BioRead state, String? key})> readBiometricKey() async {
    if (!Platform.isAndroid) return (state: BioRead.failed, key: null);
    try {
      final k = await _bio.read(key: _bioKey);
      return k == null || k.isEmpty
          ? (state: BioRead.missing, key: null)
          : (state: BioRead.ok, key: k);
    } on PlatformException catch (e) {
      return (state: bioReadError(e), key: null);
    } catch (_) {
      return (state: BioRead.failed, key: null);
    }
  }

  /// On Windows this removes a key stored by an earlier build that had the
  /// Hello switch (kept in Credential Manager under the same name).
  Future<void> clearBiometricKey() async {
    try {
      if (Platform.isAndroid) {
        await Native.forgetBiometricKey();
      } else {
        await _plain.delete(key: _bioKey);
      }
    } catch (_) {}
  }
}

/// The fingerprint prompt was closed without an answer.
class PromptClosed implements Exception {
  const PromptClosed();
}

/// [answer], or [PromptClosed] once the prompt has taken the app's place in
/// front, and the app has been back there for [patience] with no answer.
///
/// For callers that must go on when the prompt is closed with its Cancel
/// button, which the plugin never tells. It is a guess: the app can also be
/// back in front with the prompt still over it (opened again from a
/// notification, say), and a finger accepted after that counts for nothing.
/// So the unlock screen, which can wait, does without.
Future<T> orPromptClosed<T>(Future<T> answer, {Duration patience = const Duration(seconds: 3)}) {
  final done = Completer<T>();
  Timer? timer;
  var left = false;
  final listener = AppLifecycleListener(onStateChange: (state) {
    timer?.cancel();
    if (state != AppLifecycleState.resumed) left = true;
    if (state != AppLifecycleState.resumed || !left) return;
    timer = Timer(patience, () {
      if (!done.isCompleted) done.completeError(const PromptClosed());
    });
  });
  answer.then((v) {
    if (!done.isCompleted) done.complete(v);
  }, onError: (Object e, StackTrace st) {
    if (!done.isCompleted) done.completeError(e, st);
  });
  return done.future.whenComplete(() {
    timer?.cancel();
    listener.dispose();
  });
}

/// What an error from the biometric store means. The plugin reports every one
/// as the same code, with the Java exception and its causes as text; the
/// class names are Android's own, so a release build has them too.
BioRead bioReadError(PlatformException e) {
  final text = '${e.message}\n${e.details}';
  // Said by Android itself, and only when the key can never be used again.
  if (text.contains('KeyPermanentlyInvalidated')) return BioRead.changed;
  // The finger was accepted, but what is stored was not sealed with the key
  // the phone now holds.
  if (text.contains('AEADBadTagException')) return BioRead.missing;
  if (text.contains('Biometric authentication error [')) return BioRead.cancelled;
  return BioRead.failed;
}

/// Android foreground service that keeps the process (and so the SSH
/// sockets, which live in the main isolate) alive in the background.
class SessionKeeper {
  static bool _init = false;
  static bool _running = false;
  static void Function()? onDisconnectAll;

  static Future<void> update(int sessions) async {
    if (!Platform.isAndroid) return;
    await Native.keepEngine(sessions > 0);
    try {
      if (sessions == 0) {
        if (_running) {
          _running = false;
          await FlutterForegroundTask.stopService();
        }
        return;
      }
      final text =
          '$sessions SSH session${sessions == 1 ? '' : 's'} active';
      if (!_init) {
        _init = true;
        FlutterForegroundTask.initCommunicationPort();
        FlutterForegroundTask.addTaskDataCallback((data) {
          if (data == 'disconnect_all') onDisconnectAll?.call();
        });
        FlutterForegroundTask.init(
          androidNotificationOptions: AndroidNotificationOptions(
            channelId: 'sessions',
            channelName: 'Active SSH sessions',
            channelDescription: 'Shown while SSH sessions are open.',
          ),
          iosNotificationOptions: const IOSNotificationOptions(),
          foregroundTaskOptions: ForegroundTaskOptions(
            eventAction: ForegroundTaskEventAction.nothing(),
            allowWakeLock: true,
            allowWifiLock: true,
          ),
        );
      }
      if (_running) {
        await FlutterForegroundTask.updateService(
            notificationTitle: 'SSH Sync', notificationText: text);
        return;
      }
      if (await FlutterForegroundTask.checkNotificationPermission() !=
          NotificationPermission.granted) {
        await FlutterForegroundTask.requestNotificationPermission();
      }
      final r = await FlutterForegroundTask.startService(
        serviceTypes: [ForegroundServiceTypes.specialUse],
        notificationTitle: 'SSH Sync',
        notificationText: text,
        notificationButtons: const [
          NotificationButton(id: 'disconnect_all', text: 'Disconnect all'),
        ],
        callback: keepAliveCallback,
      );
      _running = r is ServiceRequestSuccess;
    } catch (_) {}
  }

  static Future<bool> batteryExempt() async {
    if (!Platform.isAndroid) return true;
    try {
      return await FlutterForegroundTask.isIgnoringBatteryOptimizations;
    } catch (_) {
      return true;
    }
  }

  /// Opens Android's battery optimisation list, where the user can set this
  /// app to unrestricted. Google Play restricts the permission that would let
  /// the app show the one-tap exemption dialog, so the app does not hold it.
  static Future<void> requestBatteryExemption() async {
    try {
      await FlutterForegroundTask.openIgnoreBatteryOptimizationSettings();
    } catch (_) {}
  }
}

@pragma('vm:entry-point')
void keepAliveCallback() =>
    FlutterForegroundTask.setTaskHandler(_KeepAliveHandler());

class _KeepAliveHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}
  @override
  void onRepeatEvent(DateTime timestamp) {}
  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}
  @override
  void onNotificationButtonPressed(String id) =>
      FlutterForegroundTask.sendDataToMain(id);
  @override
  void onNotificationPressed() => FlutterForegroundTask.launchApp();
}
