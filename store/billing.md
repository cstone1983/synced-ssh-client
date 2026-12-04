# SSH Sync Pro: billing

## What is Pro

Free, with no limits: hosts, the terminal, key generation and import, port
forwards, jump hosts, encrypted local backup.

Pro: sync between devices (any backend: your own server now, Google Drive
next), and the Pro extras as they ship. The Windows app is planned as a
separate licence; see "Windows" below.

Only the Play build sells Pro (`--dart-define=STORE=play`, set in
`play-release.yml`). Sideloaded builds (Stone Apps) and Windows builds have
no store, so everything is unlocked there.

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

## Windows (proposal, not built)

The Windows app has no Play Billing. Options:

1. **One Pro for both (recommended).** Pro bought on Android unlocks
   Windows too: the Windows app reads the Pro flag from the vault the two
   devices already share through sync. No account system, no licence keys.
   Someone who only uses Windows can't buy it there, though.
2. **Separate Windows licence** sold through a store that issues licence
   keys (e.g. Microsoft Store, or a key shop like Lemon Squeezy or
   Paddle), checked offline against a signed key. More to set up and a fee
   per sale, but it works for Windows-only users.

Either needs your decision, and option 2 needs accounts and fees.
