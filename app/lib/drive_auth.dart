import 'dart:io';

import 'package:flutter/services.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:googleapis_auth/auth_io.dart' as gauth;
import 'package:http/http.dart' as http;
import 'package:sshsync_core/sshsync_core.dart';
import 'package:url_launcher/url_launcher.dart';

import 'platform.dart';

/// Gets access tokens for Google Drive's app data folder, and nothing else:
/// the only scope ever asked for is [DriveFiles.scope]. No profile, no email,
/// no ID token. What is synced there is ciphertext either way.
abstract class DriveAuth {
  /// Android builds offer Drive only when made with --dart-define=DRIVE_SYNC=on,
  /// which the workflows pass once the Google Cloud clients exist (the
  /// repository variable DRIVE_SYNC). Before that, sign-in can only fail.
  static const androidEnabled = String.fromEnvironment('DRIVE_SYNC') == 'on';

  /// The sign-in for this platform, or null where Drive sync isn't offered
  /// (see [androidEnabled]; a Windows build made without a Google desktop
  /// client id).
  static DriveAuth? forPlatform(SecureStore secure) {
    if (Platform.isAndroid) return androidEnabled ? _AndroidDriveAuth() : null;
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      return _DesktopDriveAuth.configured ? _DesktopDriveAuth(secure) : null;
    }
    return null;
  }

  /// Asks the user to pick a Google account and allow access. Needs a
  /// screen: call it only from a button. Throws [DriveSignInException].
  Future<void> signIn();

  /// A token without asking the user. With [refresh], the last one was
  /// refused. Throws ApiException('drive_signin') when the user has to sign
  /// in again, or OfflineException when Google can't be reached.
  Future<String> token({bool refresh = false});

  /// Forget the sign-in on this device.
  Future<void> signOut();
}

/// Sign-in didn't finish. [message] is for the user.
class DriveSignInException implements Exception {
  final String message;
  final bool canceled;
  DriveSignInException(this.message, {this.canceled = false});
  @override
  String toString() => message;
}

ApiException _signInAgain() => ApiException(
    401, 'drive_signin', 'Google sign-in has expired. Sign in to Google again under Sync.');

/// Android: Google Play services' authorization client. No client id in the
/// app: Google matches the app by its package name and signing certificate,
/// which is why each signing key (Play, upload, sideload) needs an Android
/// OAuth client in the Google Cloud project.
class _AndroidDriveAuth implements DriveAuth {
  static Future<void>? _init;
  String? _last;

  Future<void> _ready() => _init ??= GoogleSignIn.instance.initialize();

  GoogleSignInAuthorizationClient get _client => GoogleSignIn.instance.authorizationClient;

  @override
  Future<void> signIn() async {
    try {
      await _ready();
      final a = await _client.authorizeScopes(const [DriveFiles.scope]);
      _last = a.accessToken;
    } on GoogleSignInException catch (e) {
      throw switch (e.code) {
        GoogleSignInExceptionCode.canceled ||
        GoogleSignInExceptionCode.interrupted =>
          DriveSignInException('Google sign-in was canceled.', canceled: true),
        GoogleSignInExceptionCode.clientConfigurationError ||
        GoogleSignInExceptionCode.providerConfigurationError =>
          DriveSignInException('Google sign-in is not set up for this copy of the app.'),
        _ => DriveSignInException('Google sign-in failed. Check the connection and try again.'),
      };
    } on PlatformException {
      throw DriveSignInException('Google sign-in failed. Check the connection and try again.');
    }
  }

  @override
  Future<String> token({bool refresh = false}) async {
    try {
      await _ready();
      final last = _last;
      if (refresh && last != null) {
        _last = null;
        await _client.clearAuthorizationToken(accessToken: last);
      }
      if (!refresh && last != null) return last;
      final a = await _client.authorizationForScopes(const [DriveFiles.scope]);
      if (a == null) throw _signInAgain();
      return _last = a.accessToken;
    } on ApiException {
      rethrow;
    } on GoogleSignInException catch (e) {
      if (e.code == GoogleSignInExceptionCode.unknownError) {
        throw OfflineException('Google sign-in unreachable');
      }
      throw _signInAgain();
    } on PlatformException {
      throw OfflineException('Google sign-in unreachable');
    }
  }

  @override
  Future<void> signOut() async {
    final last = _last;
    _last = null;
    try {
      await _ready();
      if (last != null) await _client.clearAuthorizationToken(accessToken: last);
      await GoogleSignIn.instance.signOut();
    } catch (_) {}
  }
}

/// Windows (and other desktops): Google's desktop-app flow. The browser
/// opens Google's consent page and Google redirects back to a one-time
/// listener on 127.0.0.1. The refresh token is kept in secure storage.
///
/// The client id and secret are compiled in with --dart-define. Google
/// documents that a desktop app's secret can't be kept secret; it only
/// identifies the app, and every grant still needs the user's consent.
class _DesktopDriveAuth implements DriveAuth {
  static const _id = String.fromEnvironment('DRIVE_DESKTOP_CLIENT_ID');
  static const _secret = String.fromEnvironment('DRIVE_DESKTOP_CLIENT_SECRET');
  static bool get configured => _id.isNotEmpty;
  static const _key = 'drive_refresh_token';

  final SecureStore secure;
  gauth.AccessCredentials? _creds;
  _DesktopDriveAuth(this.secure);

  gauth.ClientId get _clientId => gauth.ClientId(_id, _secret.isEmpty ? null : _secret);

  @override
  Future<void> signIn() async {
    final c = http.Client();
    try {
      final creds = await gauth.obtainAccessCredentialsViaUserConsent(
        _clientId,
        const [DriveFiles.scope],
        c,
        (url) => launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication),
      ).timeout(const Duration(minutes: 5));
      if (creds.refreshToken == null) {
        throw DriveSignInException('Google did not allow offline access. Try again.');
      }
      _creds = creds;
      await secure.write(_key, creds.refreshToken);
    } on DriveSignInException {
      rethrow;
    } on gauth.UserConsentException {
      throw DriveSignInException('Google sign-in was canceled.', canceled: true);
    } catch (_) {
      throw DriveSignInException('Google sign-in did not finish. Try again.');
    } finally {
      c.close();
    }
  }

  @override
  Future<String> token({bool refresh = false}) async {
    var creds = _creds;
    if (creds == null) {
      final rt = await secure.read(_key);
      if (rt == null) throw _signInAgain();
      creds = gauth.AccessCredentials(
          gauth.AccessToken('Bearer', '', DateTime.utc(1970)), rt, const [DriveFiles.scope]);
    }
    if (refresh || creds.accessToken.hasExpired || creds.accessToken.data.isEmpty) {
      final c = http.Client();
      try {
        creds = await gauth.refreshCredentials(_clientId, creds, c);
      } on gauth.ServerRequestFailedException catch (e) {
        // invalid_grant: the user removed access or the token aged out.
        if (e.message.contains('invalid_grant') || e.statusCode == 400 || e.statusCode == 401) {
          await secure.write(_key, null);
          _creds = null;
          throw _signInAgain();
        }
        throw OfflineException('Google sign-in unreachable');
      } catch (_) {
        throw OfflineException('Google sign-in unreachable');
      } finally {
        c.close();
      }
      if (creds.refreshToken != null) await secure.write(_key, creds.refreshToken);
    }
    _creds = creds;
    return creds.accessToken.data;
  }

  @override
  Future<void> signOut() async {
    final rt = _creds?.refreshToken ?? await secure.read(_key);
    _creds = null;
    await secure.write(_key, null);
    if (rt == null) return;
    // Tell Google to drop the grant too, so the token is useless if it was
    // copied. Best effort.
    try {
      await http
          .post(Uri.parse('https://oauth2.googleapis.com/revoke'),
              headers: {'content-type': 'application/x-www-form-urlencoded'},
              body: 'token=${Uri.encodeQueryComponent(rt)}')
          .timeout(const Duration(seconds: 10));
    } catch (_) {}
  }
}

