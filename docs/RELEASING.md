# Releasing

There is one code branch, `main`. Android and Windows build from the same
commit, because they share the core in `packages/`.

## Android

There are two Android builds, signed with different keys:

- **Sideload APK, "SSH Sync Dev" (`dev.sshsync.sshsync.dev`).** The app
  builder (cstone1983/app-builder) builds the APK from `main` and publishes
  it to the Stone Apps catalog with its own key. Nothing to do in this repo.
- **Google Play bundle (AAB), "SSH Sync" (`dev.sshsync.sshsync`).**
  `.github/workflows/play-release.yml` builds a bundle signed with the Play
  *upload key*. Google keeps the real app signing key (Play App Signing) and
  re-signs what you upload.

Only a build made with `--dart-define=STORE=play` gets the Play package id
and name (see `app/android/app/build.gradle.kts`); every other Android build
is SSH Sync Dev. The two are separate apps with separate data, so both can be
installed on one phone. To move your hosts from one to the other, export an
encrypted backup in one and import it in the other, or sync them.

A sideloaded install made before this change used `dev.sshsync.sshsync`. The
first SSH Sync Dev build installs as a new app next to it: move your data
with a backup, then uninstall the old one.

The Play build also leaves SSH Sync Pro switched off until the release
workflow passes `--dart-define=PRO_ENFORCE=true`.

### One-time setup: the upload key and the CI secrets

1. Make the upload key on your own computer. Keep the file and the password
   somewhere safe (a password manager); never commit them. If it is ever
   lost, Play Console can reset an upload key, because Google holds the app
   signing key.

   ```
   keytool -genkeypair -v -storetype PKCS12 -keystore sshsync-upload.jks \
     -alias upload -keyalg RSA -keysize 4096 -validity 10000
   ```

   With a PKCS12 keystore the key password is the same as the store
   password.

2. Turn the file into one line of base64:

   - Linux or macOS: `base64 -w0 sshsync-upload.jks > upload.b64`
     (macOS: `base64 -i sshsync-upload.jks -o upload.b64`)
   - Windows PowerShell:
     `[Convert]::ToBase64String([IO.File]::ReadAllBytes("sshsync-upload.jks")) | Set-Content upload.b64`

3. In GitHub: Settings > Secrets and variables > Actions > New repository
   secret, add these four (names exactly as written):

   | Secret | Value |
   |---|---|
   | `ANDROID_UPLOAD_KEYSTORE_BASE64` | the contents of `upload.b64` |
   | `ANDROID_UPLOAD_KEYSTORE_PASSWORD` | the keystore password |
   | `ANDROID_UPLOAD_KEY_ALIAS` | `upload` |
   | `ANDROID_UPLOAD_KEY_PASSWORD` | the same password again |

   Then delete `upload.b64`.

### Making a Play build

Either push a tag on `main` named `android-v` plus the version
(`android-v0.2.0`), or run **Actions > Play release > Run workflow**. Without
a tag the version comes from `version:` in `app/pubspec.yaml`.

- `versionName` is the tag's version (or the input, or pubspec's).
- `versionCode` is set automatically: minutes since 1 January 2026 plus
  1000, so every build gets a higher number than the one before.

The job fails if a secret is missing, if the bundle ends up signed with a
debug key, or if the bundle asks for a permission that is not in
`app/android/permissions-allowlist.txt`. When it passes, download the
`sshsync-play-aab-…` artifact from the run and upload the `.aab` in Play
Console (Testing > Closed testing > Create new release). The run's summary
shows the package id, target SDK and the bundle's SHA-256.

## Windows

A merge to `main` that raises `version:` in `app/pubspec.yaml` publishes that
version of the Windows app. There is nothing else to do: CI builds and tests
the commit, and when every job passes, `windows-release` makes the tag
`windows-v<version>` on it and a public GitHub release with the installer
(`sshsync-setup-<version>.exe`) and its SHA-256
(`sshsync-setup-<version>.exe.sha256`). It takes about 15 minutes. Installed
apps offer the update the next time they are unlocked after a start.

- A merge that leaves the version alone publishes nothing. Raise the version
  in the change that should go out, and only there. Every CI run's summary
  says what merging it would publish.
- "Higher" means higher than every version already out, not than the commit
  before. So if the checks fail, nothing is published, and the next merge
  that passes publishes the version.
- A version that is out is never changed or replaced. To fix one, raise the
  version again.
- Only versions like `1.2.3` go out this way. The part after `+` stays `1`;
  neither Android build takes its version code from it.
- The release starts as a draft and becomes public once both files are on it,
  so the app never sees half a release.
- The checks are the jobs in `ci.yml`. The Android emulator run is a separate
  workflow and does not hold up a Windows release.

The rules are in `app/tool/windows_release.py`, with tests next to it. Only
the `windows-release` job may write to the repository.

A test version is still a tag made by hand on `main`, with a dash
(`windows-v0.4.0-beta1`): `git tag`, then `git push origin <tag>`, or on
GitHub's website Releases > Draft a new release. It is marked as a
pre-release, and the app's updater skips it.

Every branch build has the installer too: the run's `sshsync-windows-installer`
artifact.

## Free and Pro on Windows

Everything in the Windows app is free for now, and stays so when Pro goes on
sale on Android. To separate the Pro features later (the list is in
`store/billing.md`), once the owner decides to: set the repository variable
`WINDOWS_PRO_ENFORCE` (Settings > Secrets and variables > Actions >
Variables) to `true`. The Windows build is then basic until a phone in the
same vault has Pro. Never before Pro can be bought on Android. A version
built before the change keeps whatever it was built with; raise the version
after it.

## Windows updates

The Windows app checks GitHub for a newer `windows-v` release when it is
unlocked (once per start; can be turned off in Settings) and from
Settings > Check for updates. It skips pre-releases, downloads the installer,
refuses it unless it matches the published SHA-256, then runs it silently and
quits; the installer upgrades in place and starts the app again.

The checksum catches a broken or swapped download. It does not protect
against someone who controls this GitHub repository, because they could
publish both files; the installer is not code-signed.

## Sync server image

The setup guide (`store/site/server.html`) and `server/deploy/*.yml` use the
ready-made image `ghcr.io/cstone1983/sshsync-server`, built for amd64 and arm64
by `.github/workflows/server-image.yml`. It never runs on a push or a merge.

- **Release:** push a `server-v1.2.3` tag on a commit that is on `main`. The
  image gets the tags `latest`, `1.2.3`, `1.2` and `sha-<commit>`.
- **Or** run the workflow from the Actions tab ("Run workflow" on `main`):
  that publishes `latest` and `sha-<commit>` only.

The first publish creates the package as **private**. Make it public once, or
nobody can pull it: github.com/cstone1983?tab=packages > sshsync-server >
Package settings > Change visibility > Public. Then check that
`docker pull ghcr.io/cstone1983/sshsync-server:latest` works on a machine that
is not signed in to GitHub.

Server changes that need a database migration should say so in the release
notes, because people update with `docker compose pull`.
