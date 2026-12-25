# Permissions and why each is needed

The Android build may only hold the permissions listed in
`app/android/permissions-allowlist.txt`; CI fails a build that asks for
anything else. This file is the reason for each, and the text to paste into
Play Console where it asks.

| Permission | Why |
|---|---|
| `INTERNET` | SSH connections to the hosts you add, sync to the server or cloud folder you choose, and the optional VPN to your own router. |
| `ACCESS_NETWORK_STATE` | Notice when the network drops, to show the disconnected banner and reconnect. |
| `USE_BIOMETRIC`, `USE_FINGERPRINT` | Optional fingerprint unlock of the vault. `USE_FINGERPRINT` comes from the biometrics library for older Android versions. |
| `CAMERA` | Scanning the QR code another of your devices shows when you add it to sync. Asked for only when you tap "Scan QR". Nothing is recorded or saved. |
| `FOREGROUND_SERVICE`, `FOREGROUND_SERVICE_SPECIAL_USE` | Keep SSH sessions you opened connected while you switch apps. See below. |
| `POST_NOTIFICATIONS` | The ongoing "SSH session active" notification that a foreground service must show, with its "Disconnect all" button. |
| `WAKE_LOCK` | Keep the CPU awake enough for open sessions to answer keep-alives while the screen is off. |
| `com.android.vending.BILLING` | Buying SSH Sync Pro through Google Play. Added by Google's billing library; the purchase itself happens in Play's own screen. |
| `*.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION` | Declared by AndroidX for its own internal broadcast receivers; app-private, no user data. |

Removed on purpose (they come from plugins):

- `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`: restricted by Play. Settings has a
  button that opens Android's battery list instead.
- `RECEIVE_BOOT_COMPLETED`: sessions cannot survive a reboot, so nothing is
  started at boot.
- `RECORD_AUDIO`, `WRITE_EXTERNAL_STORAGE`: from the camera plugin's video
  recording. QR scanning records nothing.
- `READ_EXTERNAL_STORAGE`: added by the build tools whenever a plugin asks
  for `WRITE_EXTERNAL_STORAGE`. Picking a QR picture uses the system photo
  picker, which needs no permission.

## Foreground service declaration (Play Console > App content > Foreground service permissions)

Type: **Special use** (`FOREGROUND_SERVICE_SPECIAL_USE`), subtype declared in
the manifest: "Keeps user-opened interactive SSH terminal sessions connected".

Text to paste:

> SSH Sync is an SSH terminal client. When the user opens an SSH session to
> one of their servers, the app starts a foreground service so the session
> stays connected while the user switches to another app (for example to copy
> a command from a browser) or the screen turns off. Without it Android
> closes the TCP connection and any command running in the session is lost.
> The service runs only while at least one session the user opened is
> connected, shows an ongoing notification with the number of open sessions
> and a "Disconnect all" button, and stops as soon as the last session
> closes. It does no work of its own: no sync, no polling, no data
> collection. None of the specific foreground service types (dataSync,
> remoteMessaging, connectedDevice and so on) describes keeping an
> interactive user-started terminal connection open, so special use is
> declared.

Impact if deferred or interrupted: "The user's open SSH sessions disconnect
and any command running in them is killed."

Play may ask for a short video showing the feature: record about 30
seconds on a phone: open a session, run `top`, press Home, show the
notification, come back to the running session, tap "Disconnect all".
