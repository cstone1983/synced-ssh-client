# Your steps, in order (Friday evening)

Everything here is yours to do; the code, CI and documents are ready in the
open pull request. Rough times in brackets.

## 1. Name and package id (decided)

App name and store title: **SSH Sync**. Package id: **`dev.sshsync.sshsync`**
(it can never change after the first upload).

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

1. The privacy policy's contact email is filled in.
2. The PR is merged into `main`.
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

- **Sync server image** (before testers try server sync). The setup guide
  (Pages site, "Run your own sync server") tells people to pull
  `ghcr.io/cstone1983/sshsync-server`. Publish it once: push a tag
  `server-v0.1.0` on main, or Actions > Server image > Run workflow. Then
  make the package public (your GitHub profile > Packages > sshsync-server
  > Package settings > Change visibility > Public). Details in
  `docs/RELEASING.md`.
- **Google Drive sync** (the app side is built; this is what turns it on).
  Google matches the Android app by package id and signing certificate, so
  this waits for the app signing SHA-1, which only exists after the first
  upload. In the Google Cloud console:
  1. New project "SSH Sync". APIs & Services > Library > enable **Google
     Drive API**.
  2. Google Auth Platform > Branding: app name SSH Sync, your support
     email, home page and privacy policy links (the Pages site). No logo:
     a logo is what triggers Google's brand review.
  3. Audience: External. Data access: add the one scope
     `https://www.googleapis.com/auth/drive.appdata` (Google lists it as
     non-sensitive, so no security review). Then **Publish app**: while it
     is in "Testing", only listed test users can sign in and their grants
     expire after 7 days.
  4. Clients > Create client > Android, package `dev.sshsync.sshsync`, with
     the **app signing key SHA-1** from Play Console > Test and release >
     App integrity > App signing. Make a second Android client with the
     **upload key** SHA-1 (for builds you install yourself), and one for
     the Stone Apps sideload build with its own package id and SHA-1.
  5. Clients > Create client > Desktop app, for Windows. Save its client id
     and secret as repository secrets `DRIVE_DESKTOP_CLIENT_ID` and
     `DRIVE_DESKTOP_CLIENT_SECRET`; the Windows build hides Drive without
     them.
  6. GitHub > repository Settings > Secrets and variables > Actions >
     Variables: add `DRIVE_SYNC` = `on`. Android builds made after that
     offer Google Drive; before it they don't show it at all.
  No client id goes in the Android app.
- **Products** (after a build with billing is uploaded; I'll tell you):
  Monetize > Subscriptions: `sshsync_pro` with base plans `monthly`
  ($2.99, auto-renewing) and `yearly` ($19.99, auto-renewing); Monetize >
  In-app products: `sshsync_pro_lifetime` ($29.99). Details in
  `store/billing.md`.
- On your own phone, the Play build and the sideloaded Stone Apps build
  share the package id but not the signing key, so one has to be
  uninstalled before the other installs. Export a backup or sync first.
