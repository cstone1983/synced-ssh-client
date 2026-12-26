# Status

Last updated 2026-12-25.

## Home VPN (December 2026)

WireGuard inside the app, on Android and Windows, for the app's own
connections only: SSH sessions, their forwards, key installs and sync with
your own server. The rest of the device never goes through it, and the
system's VPN is not used or replaced. Google Drive sync, purchases and update
checks go out as usual.

- `packages/homevpn/`: wireguard-go and gVisor's network stack (MIT, Apache
  2.0) as a native library, built from source by `hook/build.dart` during the
  Flutter build. It needs Go; where Go is missing or too old, the hook fetches
  one pinned version and checks its SHA-256. No administrator rights, driver,
  Android VPN permission or notification. Adds about 3 MB to a download.
- The library listens on 127.0.0.1 for the app, which has to show a random
  token first, so other programs on the device can't use the tunnel.
- `packages/core/lib/src/vpn/`: setups in the vault, and `HomeVpn`, which
  decides per connection. A host goes through the VPN when its address or
  name belongs to the setup's networks and this device is not in one of them.
  In one of them, it is tried directly first. A stranger's machine at the same
  address on another network shows a different host key; the app then goes
  through the VPN before it asks about that key. A host can also be set to
  always or never use it (host editor, "Home VPN").
- The switch is in Settings and as a button in the header of the hosts page,
  which also says in words how it stands: off, on, connecting, connected,
  paused or failed. It asks before turning off when open sessions go through
  the VPN.
- Setups are a new kind of vault record, `vpn`. The vault's format and
  encryption are unchanged. The private and preshared keys are sealed once
  more inside the record, because an app version that doesn't know the kind
  keeps the fields it can't read as plain text in its local database.
  Backups hold them sealed under the backup's own key.
- A key made here shows only its public half, for the router. A
  configuration made by the router can come from a file, a QR code or the
  clipboard.
- One setup per device is best. Two devices can share one, but WireGuard lets
  only the last one speak: the other stops within about 15 seconds, says which
  device took over, and stays off until someone turns it on or opens a host.
  Sync never takes a shared setup by itself.
- Free for everyone for now.

Checked in CI: the native library on Linux and Windows against a stand-in home
network, and against the Linux kernel's own WireGuard; the app's screens; the
whole path on an Android emulator and a Windows runner. Not checked: a real
router, a phone moving between Wi-Fi and mobile data, and whether Windows
Firewall asks about the app (`docs/MANUAL_TESTS.md`, "Home VPN").

## Suggested hosts (December 2026)

A host can be put on a waiting list on the sync server (`sshsync
suggest-host`, run on the server) and added or dismissed in the app. The
vault, its format and its encryption are unchanged: the app writes an added
host itself. The list is the one thing on the server that isn't encrypted;
it holds a name, address, port, username and perhaps a login's name, and an
entry is deleted once
dealt with. A login's name is matched on the device, which never tells the
server the outcome. Details in `server/README.md`, "Suggested hosts".

- Server: `app/suggestions.py`, one new table. Existing databases get it at
  the first start; an older server ignores it.
- App: `packages/core/lib/src/sync/suggestions.dart` (checks what the server
  sends), `SyncService` and `SuggestedHosts` in `app/lib/ui/hosts.dart`.
- Not with Google Drive sync, which has no server to hold a list.

## Exporting a private key (December 2026)

A saved credential's key can be saved as a file (Vault, "Export private
key"), on Android and Windows. Every export asks again, also while the app is
unlocked: the fingerprint where fingerprint unlock is on, otherwise or when
that fails the master passphrase (`confirmOwner`). The check has its own path
and changes neither the lock nor the fingerprint setting. The file has no
passphrase, and the app says so first. It goes straight to the place the user
picks; the app writes no copy of its own.

## Windows app (December 2026)

Out as 0.3.0 (test builds went up to 0.2.1). From there on, a merge to `main`
that raises the version publishes it, and installed apps offer the update
(`docs/RELEASING.md`).

Fixed or added since 0.1.0:

- The Visual C++ runtime ships next to the exe. 0.1.0 did not start on a PC
  that lacked it.
- One running copy; a second start brings the window forward. The window
  reopens where it was, has a smallest size, the name "SSH Sync" and a title
  bar in the app's theme.
- Closing the window asks when sessions are open, and ends them cleanly.
- Terminal keys follow Windows Terminal: Ctrl+C copies a selection and
  otherwise interrupts, Ctrl+V and Shift+Insert paste with the paste checks
  (Ctrl+V used to skip them), Ctrl+A reaches the shell, Alt+key and Ctrl with
  punctuation send the right codes, Shift+PgUp/PgDn scroll back, Alt+F4
  closes. Session shortcuts work from anywhere in the window. The list is in
  Settings.
- Copied secrets stay out of clipboard history (Win+V) and cloud clipboard,
  and are cleared when the app closes.
- RSA 4096 keys come from Windows itself instead of slow Dart code.
- Installer: closes a running copy, removes files a new version no longer
  has, shows up properly in the Apps list, and on uninstall asks before
  touching the vault (kept by default).
- Free and Pro: everything is free on Windows for now. The split is built but
  switched off; `store/billing.md`, "Windows", lists what is set aside for
  Pro. It goes on only when the owner says so.

Checked on every push by two CI jobs on a real Windows machine:
`windows-app` drives the app (`app/integration_test/windows_test.dart`), and
`windows-installer` installs 0.1.0, updates it the way the updater does,
uses the app with real key presses, uninstalls and installs again
(`tests/windows/installed_app.ps1`). Both keep screenshots.

Still needs a real PC: SmartScreen's warning for an unsigned installer,
Win+L with a real lock screen, high-DPI and several monitors, Google Drive
sign-in (needs the desktop client id, `store/CHECKLIST.md`), and the first
update from one published release to the next.

Not built: Chinese/Japanese/Korean input methods in the terminal (dead keys
and AltGr work), Windows Hello unlock, code signing (costs
money).

## Play Store release prep (December 2026)

Goal: sell on Google Play as a freemium app (see the task brief in the
project). First milestone: a closed-testing upload of the current app (free,
with self-hosted sync). Drive sync, Play Billing and the paywall follow as
updates during the 14-day closed test.

Done on branch `claude/project-thread-obg9gi`:

- `.github/workflows/play-release.yml`: signed AAB from repository secrets
  (upload key, Play App Signing), versionCode from the clock, permission
  allowlist check, never writes the key to the repo. See `docs/RELEASING.md`.
- Target and compile SDK 36 (Play requires API 36 from 31 Aug 2026).
- Removed permissions Play restricts or the app does not need:
  `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` (Settings now opens the system list
  instead), `RECEIVE_BOOT_COMPLETED`, `RECORD_AUDIO`,
  `WRITE_EXTERNAL_STORAGE`. CI fails if a new permission appears
  (`app/android/permissions-allowlist.txt`).
- QR scanning moved from `mobile_scanner` (ML Kit, which sends usage data to
  Google) to `flutter_zxing` (zxing-cpp, on device). This is what lets the
  Data safety form say "no data collected". Needs a phone test.
- `store/`: listing text, Data safety, content rating, App content answers,
  permission and foreground-service notes, closed testing plan, the owner's
  release-day checklist (`store/CHECKLIST.md`), and the privacy policy site
  (`store/site`, published by `pages.yml`).
- New launcher icon (adaptive, with a themed layer), Windows icon, Play icon,
  feature graphic, and phone / 7" / 10" tablet screenshots rendered from the
  real screens with demo data (`app/test/store_screenshots_test.dart`,
  `store/graphics/make_graphics.py`).

Decided: the app is SSH Sync, package id `dev.sshsync.sshsync`. Waiting on the
owner: Play Console account, upload key and secrets.

SSH Sync Pro (Play build only): Play Billing with monthly, yearly and
lifetime plans, checked on the device; sync is gated behind Pro (connect,
join, add device and the sync engine); a paywall screen with restore; a Pro
row in Settings. Sideloaded builds stay fully unlocked. Tested
with unit tests (core `pro_test.dart`) and widget tests of the gate
(`app/test/pro_test.dart`); a real purchase needs the Play Console products
and a closed-testing build. Prices, product ids, the verification choice
and the Windows licence options are in `store/billing.md`.

Decided: device names are encrypted on Google Drive.

### Google Drive sync (built, waiting on the Google Cloud setup)

A second sync backend, Pro like the server, that keeps the vault in the
app's hidden folder of the user's own Google Drive (scope `drive.appdata`
only). Core: `packages/core/lib/src/sync/cloud.dart` (the format, over a
small file interface) and `drive.dart` (Drive's REST API). App:
`app/lib/drive_auth.dart` (Google sign-in: Play services on Android, the
desktop loopback flow on Windows) and the Drive paths in `SyncService`,
the Sync screen and the join screen.

- Nothing readable reaches Drive: records use the same sealed, padded
  blobs as the server; device names, removals and the keyslot are sealed
  too. File names are `log.<random device id>.<n>` and the like.
- Each device writes only its own files (a log of change batches, folded
  into a snapshot every 40), so devices never overwrite each other.
- Nothing in the folder is believed unless it opens with the vault key or
  the sync key. Someone who gets into the Google account (or a bug in
  another app) can delete the folder, which the app detects and offers to
  upload again, or add junk, which is skipped; they cannot add a host,
  replace the keyslot, remove a device or add one. This is the Drive side
  of review finding S1: Drive has no tokens or pairing codes at all, so the
  "any token can act as admin" hole doesn't exist there.
- Removing a device writes a sealed marker: the removed device stops, the
  others stop reading it, and the remover uploads its copy again. It is a
  marker, not a lock: a removed device still holds the vault key, so a
  stolen device needs a new vault key (S2, not built).
- "Delete SSH Sync data from Google Drive" empties the folder.

Tests: `packages/core/test/cloud_test.dart` (12 tests against an in-memory
Drive behind the real REST calls, including planted files) and
`app/test/drive_sync_test.dart` (two app instances: connect, join, remove,
delete).

To turn it on: the Google Cloud project, the OAuth clients and the
repository variable `DRIVE_SYNC=on` in
`store/CHECKLIST.md`, which need the Play app signing SHA-1 from the first
upload. Not yet tried on a real phone or PC.

### Earlier blockers, built (December 5)

- **Sessions after a swipe-away (Android).** The Flutter engine, which holds
  every SSH socket, now belongs to the process (FlutterEngineCache) instead
  of the Activity, so swiping the app out of recents no longer closes the
  sessions. With no session open it is released as before. Needs a phone
  test (MANUAL_TESTS.md, Background and reconnect).
- **RSA 4096 generation.** Android's own generator makes the key in a second
  or two; the numbers are checked in Dart before use, and the pure-Dart
  generator remains the fallback (and the Windows path, a few seconds on a
  PC). Ed25519 stays the main button.
- **A server restored from an older backup.** The server reports its latest
  change number and whether it still has the newest record the device
  knows (`went_back` on `/v1/pull`). A device that finds it gone back reads
  everything again and uploads what the server lost, with no conflicts of
  its own, and the Sync screen says so for a week. This also catches the
  case where other devices pushed past its old cursor first. Needs the
  updated server.

Not started yet: first-run Pro onboarding, server finding S1 (signed admin
actions, fix plan round 5), the remaining items under "Not built" below.

## Review fixes (22 December 2026)

- Passphrase: a change survives the vault locking halfway, the new keyslot is
  opened once before it is saved, and unlocking checks that the key inside is
  this vault's. Keyslots carry a counter (`rev`), so an older one from a
  restored server is replaced with the current one. Keyslots from older apps
  have none and are judged by the server's version number, as before.
- SSH: one-time codes after a password or a key, servers that only take the
  password as an answer to a question, jump hosts behind jump hosts, a clear
  stop when a jump host was deleted, limits on servers that go silent
  (`ConnectLimits`), and one connection per tab (`ConnectAbort`).
- Installing a key keeps the last key in a file with no final line break.
- Import: hosts never get a saved login by username alone; jump hosts that
  were already saved are linked.
- Sync: a reply that stops halfway ends with "offline" and is tried again.

## Earlier status (2026-11-21)
 Phases 2–6 of `PLAN.md` were built in one pass, plus
most of Phase 7 (packaging). Nothing here has been run on a physical Android
phone or a physical Windows PC yet; that is what `MANUAL_TESTS.md` is for.

## What was verified, and how

| Area | How it was checked | Result |
|---|---|---|
| Sync server | 51 pytest tests; run live with uvicorn; Docker image built and exercised in CI | passes |
| Vault, encryption, backup | Unit tests on real libsodium: round trip, wrong passphrase, every byte tampered, blob moved to another record, passphrase change | passes |
| Merge and clocks | Unit tests for every merge case, plus 200 random three-replica runs that must converge | passes |
| Sync engine | Two engines against an in-memory server: add, offline edits, conflict, delete, lost reply, paging, revoke, keyslot | passes |
| Acceptance (a)–(d) | Two real engines against the real server (uvicorn locally, Docker in CI); server database and WAL scanned for plaintext | passes |
| SSH | Real OpenSSH server: password, key, key→password, wrong password retry, trust on first use, changed host key, install key, jump host, local/remote/SOCKS forwards | passes locally and in CI |
| Key import | Against `ssh-keygen` and `puttygen` output: OpenSSH, legacy PEM, PuTTY v2 and v3, five key types, encrypted and not | passes |
| App UI | Built for Linux and driven in a virtual display: create vault, wrong/right unlock, quick connect, host-key prompt, password prompt, live terminal, save host, generate key, connect to sync server (HTTP refused until allowed), add-device QR, settings, phone-width layout | works |
| Android APK, Windows build + installer | GitHub Actions | see the latest run |

Total: 110 core tests, 51 server tests, 2 app tests.

## Not verified (needs your devices)

- Anything Android-specific at run time: the foreground service and its
  notification, fingerprint unlock on a real phone's Keystore (the emulator run
  covers it on stock Android, across an update), FLAG_SECURE, the
  sensitive-clipboard flag, QR scanning, the on-screen keyboard and extra-keys
  row, Doze behaviour.
- Whether sessions survive swiping the app out of recents on Android, now
  that the engine is cached (built December 5). Some phone makers kill the
  whole process anyway; the app tells you on next start if sessions were
  cut off.
- Argon2id unlock time on your phone (expected well under a second).

## Deviations from the plan

1. **No `drift`.** The local database is one generic `records` table accessed
   through the `sqlite3` package directly. With every record type merged
   field by field in the same way, typed tables and code generation added
   moving parts without adding safety. Search and sort happen in memory,
   which is fine for hundreds of hosts.
2. **No Riverpod.** One `ChangeNotifier` (`App`) plus `ListenableBuilder`.
3. **No interim "device key" stage.** The vault and passphrase exist from the
   first run, so there was never a build that stored secrets differently.
4. **Outbox is a `dirty` flag per record**, with changed fields derived from
   clocks, rather than a separate table. Same behaviour, one less thing to
   keep consistent.
5. **A revoked device does not erase itself.** It stops syncing and tells
   you. Auto-erase on a server's say-so would let a server bug or a restored
   backup wipe your devices. "Erase this device" is in Settings.
6. **Password retry reconnects.** The SSH library offers a password once per
   connection, so after a refusal the app asks again and reconnects (up to
   twice).
7. **Desktop typing bypasses the terminal widget's text-input path**, which
   duplicated characters under fast typing. Keys are read directly instead.
   Side effect: no IME composition (Chinese, Japanese, Korean) in the desktop
   terminal; dead keys and AltGr work.
8. **`package:flutter/material.dart` is used although Flutter 3.50 deprecates
   it** in favour of `material_ui`: `xterm` 4.0.0 still depends on the old
   library and the two do not mix.
9. **Linux desktop also builds.** It was needed to see the UI during
   development; it is not a supported target.

## Not built

- **Sync through the jump host.** Jump hosts for SSH sessions work. Routing
  the sync HTTP traffic through one is not built; use TLS, WireGuard, or a
  LAN address for the sync server for now.
- **Secure memory for keys.** Keys are zeroed on lock but held in ordinary
  Dart memory while unlocked, not in libsodium's guarded allocations.
- **Automated UI tests** beyond two smoke tests.
- **UI mockups were never available to me**, so the screens follow the
  written description (structure, colours, fonts), not the drawings.

## Known rough edges

- `xterm` 4.0.0 is unmaintained upstream (see PLAN 1.7). It works on Flutter
  3.50 today. The terminal is isolated in `app/lib/ui/terminal.dart` if it
  needs replacing.
- RSA-4096 generation falls back to pure Dart, a few seconds on a PC, if the
  system's own generator fails.
- The CI APK (and the app builder's sideload build) keep their own signing;
  the Play bundle is signed with the upload key from secrets.
- The first Linux run asks for a keyring password; that is the desktop
  keyring, not this app, and does not apply to Android or Windows.
