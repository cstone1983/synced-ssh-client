# Your steps, in order (Friday evening)

Everything here is yours to do; the code, CI and documents are ready in the
open pull request. Rough times in brackets.

## 1. Decide the package id (2 min)

The name is decided: SSH Sync. Still to answer: the package id,
`dev.sshsync.sshsync` (current) or `com.stoneyshome.sshsync`, and whether the
store title is the bare "SSH Sync" or "SSH Sync: Encrypted SSH Client". The
package id can never change after the first upload. If it changes, I update
the build before you run step 5.

## 2. Create the Play Console developer account (20 min, then Google's wait)

1. https://play.google.com/console/signup > **Yourself** (personal account).
2. Pay the one-time **US$25** registration fee.
3. Developer name: what the store shows under the app (your name or a
   brand). Contact email: shown publicly on the listing.
4. Identity verification: a government ID; Google may take from hours to a
   few days. Also verify the phone number and, when asked, install the Play
   Console app on your Android phone to verify the device.
5. Setup > Payments profile: needed later to sell Pro (bank details, tax
   info). It can wait until billing ships, but it also takes a while to
   verify, so starting now helps.

Nothing below in Play Console works until verification finishes.

## 3. Upload key and CI secrets (10 min)

Follow docs/RELEASING.md > "One-time setup". It ends with four repository
secrets: `ANDROID_UPLOAD_KEYSTORE_BASE64`, `ANDROID_UPLOAD_KEYSTORE_PASSWORD`,
`ANDROID_UPLOAD_KEY_ALIAS`, `ANDROID_UPLOAD_KEY_PASSWORD`. Save the
keystore file and password in your password manager.

## 4. Merge the pull request and publish the privacy policy (5 min)

1. Give me the contact email for the privacy policy (or edit
   `store/site/privacy.html` yourself: replace `CONTACT_EMAIL`, twice). The
   site job refuses to publish while the placeholder is there.
2. Merge the PR into `main`.
3. Settings > Pages > Build and deployment > Source: **GitHub Actions**.
   Then Actions > Store site > Run workflow. The policy appears at
   https://cstone1983.github.io/synced-ssh-client/privacy.html

## 5. Build the bundle (15 min, mostly waiting)

Actions > **Play release** > Run workflow (branch `main`, version blank or
`0.2.0`). When it is green, download the `sshsync-play-aab-…` artifact and
unzip it: `app-release.aab`.

## 6. Create the app in Play Console (30 to 45 min)

1. Create app: name from step 1, default language English (US), **App**,
   **Free** (Pro is an in-app purchase; a free app can never become paid,
   but it can sell in-app products). Tick the declarations.
2. Policy > App content: fill every form from `store/app-content.md`,
   `store/data-safety.md`, `store/content-rating.md` and
   `store/permissions.md` (foreground service).
3. Store presence > Main store listing: text from `store/listing.md` (v1).
   Graphics from `store/graphics/`: app icon `icon-512.png`, feature
   graphic `feature-graphic-1024x500.png`, phone screenshots
   `screenshots/phone-*.png`, 7-inch tablet `screenshots/tablet7-*.png`,
   10-inch tablet `screenshots/tablet10-*.png`.
4. Testing > Closed testing > Create track (e.g. "beta"). Countries: pick
   yours or all. Testers: the Google Group's email (step 7).
5. Create new release > upload `app-release.aab`. Accept **Play App
   Signing** (Google makes and keeps the app signing key; your key is only
   the upload key). Release notes: "First test build." Review > Start
   rollout to Closed testing. Then Publishing overview > Send for review.

## 7. Testers (ongoing)

Create the Google Group and send the invite from `store/closed-testing.md`
once the opt-in link exists (Closed testing > your track > Testers > copy
link). Twelve must stay opted in for 14 days in a row.

## After the first upload (not Friday)

- **Drive OAuth client:** Google Cloud console > new project > OAuth consent
  screen (External, app name, your email, scope `drive.appdata`) > Clients >
  Android client with the package id and the **SHA-1 of the app signing
  key** from Play Console > Test and release > App integrity > App signing.
  Add a second Android client with your upload key's SHA-1 for local test
  builds, and a Desktop client for Windows. That SHA-1 only exists after
  the first upload, which is why this waits.
- **Products** (after a build with billing is uploaded; I'll tell you):
  Monetize > Subscriptions: `sshsync_pro` with base plans `monthly` and
  `yearly`; Monetize > In-app products: `sshsync_pro_lifetime`.
- On your own phone, the Play build and the sideloaded Stone Apps build
  share the package id but not the signing key, so one has to be
  uninstalled before the other installs. Export a backup or sync first.
