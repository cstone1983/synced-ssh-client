# Closed testing plan

A personal Play developer account created after November 2023 has to run a
closed test with **at least 12 testers who stay opted in for 14 days in a
row** before it can apply for production access. The 14 days only count
while 12 or more are opted in, so recruit a few spares (aim for 15 to 20).

## How it runs

1. **Day 0:** first build in the closed track, approved by Google's review
   (allow a few days for a new account's first review).
2. **Testers join:** they join the Google Group, open the opt-in link and
   install from Play. The 14-day clock runs from the day the 12th tester
   is opted in.
3. **During the 14 days:** ship updates to the same track (Drive sync,
   billing, paywall). Each update is reviewed, usually faster than the
   first. Ask testers to open the app every few days; Google looks at
   engagement when you apply, not only the head count.
4. **Day 14+:** Play Console > Dashboard > Apply for production. It asks
   how you recruited testers, what feedback came in and what you changed.
   Keep short notes as you go (feedback.md below is a template).

## Managing testers

Simplest: a Google Group (groups.google.com), e.g. `sshsync-testers`, set to
"anyone can ask to join" or invite-only. In Play Console > Testing > Closed
testing > your track > Testers, add the group's email. New members get
access without another upload. Testers need a Google account on an Android
phone; it must be the account they use for the Play Store.

## Invite text

Send this by message or email, with the two links filled in:

```
Hi! I've built an SSH client for Android called SSH Sync, and I need testers for two weeks before Google lets me publish it. Would you help?

What it takes:
1. Join the tester group: GROUP_LINK
2. Open the opt-in link on your phone and tap "Become a tester": OPT_IN_LINK
3. Install SSH Sync from the Play Store page that opens.
4. Keep it installed for at least 14 days and open it every few days. If you have an SSH server (a Raspberry Pi, a VPS, a NAS), try connecting to it.

It has no ads, no account and collects no data. Anything odd, just tell me, or use "Send feedback" on its Play Store page. Thank you!
```

## Tester checklist (short)

Give this to testers who want to do more than install it. Based on
docs/MANUAL_TESTS.md, cut to what anyone with one phone can do.

```
SSH Sync test list. Tick what you try, note anything odd.

Setup
[ ] Create a vault with a passphrase of 12+ characters. Close the app, reopen, unlock.
[ ] Turn on fingerprint unlock in Settings, lock, unlock with your finger.

Connecting (needs any SSH server)
[ ] Quick connect user@host. Accept the host key. Log in with your password.
[ ] Save the host. Connect again from the host list.
[ ] Generate an Ed25519 key, "Install on server", reconnect without a password.

Terminal
[ ] Run htop or top, then vim or nano. Rotate the phone: the screen redraws.
[ ] Use the extra keys row: Ctrl+C stops a running command, arrows and Tab work.
[ ] Pinch to zoom. Copy some output and paste it.
[ ] Press Home, wait 10 minutes with the screen off, come back: the session is still alive.
[ ] Turn off Wi-Fi with a session open, turn it on again, tap Reconnect.

Vault
[ ] Settings > Export backup. Note where it saved.
[ ] Change the master passphrase. Lock, unlock with the new one.

Tell me: your phone model and Android version, and anything confusing or broken.
```

## feedback.md template

Keep a running log for the production application:

| Date | Tester (first name) | Phone / Android | What they reported | What changed |
|---|---|---|---|---|
