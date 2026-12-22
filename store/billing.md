# SSH Sync Pro: billing

## What is Pro

Free, with no limits: hosts, the terminal, key generation and import, port
forwards, jump hosts, encrypted local backup.

Pro: sync between devices (any backend: your own server now, Google Drive
next), and the Pro extras as they ship. On Windows everything is free for now;
see "Windows" below.

Only the Play build sells Pro (`--dart-define=STORE=play`, set in
`play-release.yml`). Sideloaded builds (Stone Apps) have no store, so
everything is unlocked there.

## Products (create these in Play Console)

| Plan | Play product | Price (US) |
|---|---|---|
| Monthly | Subscription `sshsync_pro`, base plan `monthly`, auto-renewing every month | $2.99 |
| Yearly | Same subscription, base plan `yearly`, auto-renewing every year | $19.99 |
| Lifetime | In-app product `sshsync_pro_lifetime` (one-time) | $29.99 |

The ids and fallback prices live in `ProCatalog`
(`packages/core/lib/src/pro/pro.dart`). Play shows the buyer the price in
their own currency; the fallback is only shown if Play can't be reached.

## Verification: on the device (chosen for now)

Two ways to check a purchase:

1. **On the device (built).** The app asks Google Play's billing service on
   the phone what the signed-in Google account owns, on every start, after a
   purchase and on "Restore purchases". It acknowledges new purchases (Play
   refunds anything not acknowledged within 3 days).
   - Fits the product: no server of ours sees who bought what, and the
     privacy policy and Data safety answers stay "no data collected".
   - Works with self-hosted sync, where there is no server of ours at all.
   - Weakness: a rooted, patched phone can fake "owned". For a $3 app that
     is an accepted loss; it can't touch other users.
2. **On a server.** The app sends each purchase token to a server, which
   asks the Google Play Developer API and keeps the result.
   - Catches forged purchases and refunds promptly.
   - Needs a server we run, a Google Cloud service account, and a record of
     purchase tokens per user: new data collected, and a server to keep up.

Recommendation: keep on-device. Revisit only if piracy shows up in Play's
order reports.

Offline: a confirmed subscription keeps working for 14 days without
reaching Play; lifetime never lapses. When a subscription ends, sync pauses
on that device and nothing is deleted; it resumes when Pro is back.

## Windows: everything free for now, one Pro for both later

Decided December 21, 2026: every feature of the Windows app is free for now.
These are set aside to separate into Pro later:

- sync
- port forwards
- split view
- extra terminal themes

That happens only when the owner says so, not by itself when Pro goes on sale
on Android. The rest of this section describes the separation, which is built
and switched off.

When it is on, Pro is bought in the Android app and covers the
Windows app too. No licence keys, no second store, no account system. Someone
without an Android phone can't buy it.

**How the PC finds out.** The Android app writes what Google Play confirmed
into the vault, as an ordinary setting record (`SharedPro` in
`packages/core/lib/src/pro/pro.dart`): which product, and when Play last
confirmed it. It is sealed and synced like every other record, so neither the
server nor Google Drive can read it, and nothing about encryption or the vault
format changed. Each Android device writes only its own record.

**Sync is itself Pro, so a free PC may connect but not sync.** Without Pro it
only looks for that record in what the vault's other devices send, and keeps
nothing else. If the PC is the first device, it uploads its vault once so the
phone has something to join. When the record appears, sync starts by itself
(the PC looks every sync interval, a minute by default).

**When it ends.** Lifetime never lapses. When a subscription ends, the phone
says so with one last sync, and the PC pauses sync and the other extras.
Nothing is deleted. If the phone hasn't confirmed the subscription for 30
days (`SharedPro.grace`), the PC pauses too, and says to open the app on the
phone. The phone renews the date at most once a day.

**What Pro unlocks once both switches are on** (`ProFeature.android`,
`ProFeature.windows`):

| | Android free | Windows free |
|---|---|---|
| Hosts, groups, search, tabs | yes | yes |
| Password and key logins, making and importing keys | yes | yes |
| Jump hosts | yes | yes |
| Import from PuTTY and ssh_config, encrypted backup | yes | yes |
| Auto-lock, updates | yes | yes |
| Port forwards | yes | Pro |
| Split view | yes | Pro |
| Extra terminal themes | yes | Pro |
| Sync | Pro | Pro |

**The switches.** Each build unlocks everything until its own switch is on:
`PRO_ENFORCE` in `play-release.yml` for Android, and the repository variable
`WINDOWS_PRO_ENFORCE` for Windows (`ci.yml`). Turning on Android leaves
Windows free. Windows goes on only when the owner decides, and never before
Android, because a gated PC can't be unlocked until someone can buy Pro.
The sideload build (SSH Sync Dev) has no store and never tells the vault it
has Pro, so it can't unlock a PC; the Play build with a promo code can.

**Weakness, accepted:** someone who edits their own vault can write that
record themselves, as a patched phone can fake a purchase. It affects nobody
else.
