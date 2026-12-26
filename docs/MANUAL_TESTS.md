# Manual test checklist

Run on a real Android phone and a real Windows PC. Automated tests cover the
logic; this covers what only a device can show. Tick each box per platform.

## Setup
- [ ] Install. Create a vault. A passphrase under 12 characters is refused; mismatched repeats are refused.
- [ ] Close and reopen: the unlock screen appears; a wrong passphrase is refused; the right one opens.

## Connecting
- [ ] Quick connect `user@host`: host-key prompt shows a fingerprint that matches `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` on the server.
- [ ] "Save this host" after quick connect creates the host and a prompt-for-password credential.
- [ ] Password login with a stored password.
- [ ] Key login: generate an Ed25519 key, "Install on server", accept "Key only", reconnect without a password prompt.
- [ ] Key → password fallback: credential with a key the server does not know plus the right password connects.
- [ ] Wrong stored password: you are asked again; Cancel ends cleanly.
- [ ] Server with keyboard-interactive / 2FA prompts for each answer.
- [ ] Change the server's host key (or point the host at another machine): the red "Host key has changed" dialog appears, shows old and new, and defaults to not connecting.
- [ ] Host with a jump host connects through it; both hops ask to trust their keys the first time.

## Terminal
- [ ] `htop`, `vim`, `tmux` draw correctly; resize/rotate reflows.
- [ ] Colours: `ls --color`, a 256-colour and a truecolour test script.
- [ ] Select text, copy, paste. Windows: Ctrl+Shift+C / Ctrl+Shift+V.
- [ ] Tap a URL in output: "Open" appears and opens the browser.
- [ ] Font zoom: pinch (Android), Ctrl+wheel and Ctrl+plus/minus (Windows).
- [ ] Two sessions as tabs; switch screens and come back: scrollback intact.
- [ ] Android: extra-keys row. Ctrl then `c` interrupts; Esc, Tab, arrows, Home/End, PgUp/PgDn work; Ctrl/Alt highlight while armed.
- [ ] Android: Paste is the first key; ^C interrupts; the arrows stay at the right end while the rest scrolls. Holding an arrow or PgUp/PgDn repeats it. Alt then ← in bash moves back a word.
- [ ] Paste two or more lines: a dialog asks first (Paste / As one line / Cancel). One line ending in a newline pastes without running.
- [ ] Long-press the terminal and let go: a menu offers Paste, Copy, Select all, and Open link when pressing on a link.
- [ ] Type `exit`: the session ends and does not reconnect. Lock and unlock: the app opens on the session you were in.
- [ ] Android: hardware keyboard types correctly, including Ctrl combinations.
- [ ] Windows: Ctrl+Tab / Ctrl+Shift+Tab switch tabs, Ctrl+Shift+W closes, Ctrl+Shift+T focuses quick connect, split view shows two sessions.
- [ ] Windows: Ctrl+C with text selected copies it and does not interrupt; Ctrl+V pastes and asks before several lines; Alt+F4 with a session open asks first.
- [ ] Windows: type quickly and with AltGr characters (`@`, `{`, `|` on non-US layouts): no doubled or missing characters.

## Background and reconnect (Android)
- [ ] With a session open, a notification "1 SSH session active" appears; "Disconnect all" works.
- [ ] Press Home, wait 10 minutes with the screen off, return: the session is still alive (`date` responds).
- [ ] With a session open, swipe the app away from recents. The notification stays. Tap it (or open the app): the same session is there, still connected (`date` responds), and the vault is locked or not as auto-lock says.
- [ ] With no session open, swipe the app away, open it: it starts fresh, on the unlock screen.
- [ ] After a swipe-away with a session open, "Block screenshots everywhere" still blocks screenshots if it is on.
- [ ] Turn off Wi-Fi: the session shows a disconnected banner with Reconnect. With "Reconnect automatically" on, it retries with growing delays.

## Port forwarding
- [ ] Local forward: browser on the device reaches a web UI on the server's LAN.
- [ ] Remote forward and SOCKS forward show as active in the session bar; a taken port shows an error instead.

## Vault
- [ ] Import an OpenSSH key (encrypted and not) and a PuTTY `.ppk`; copy/export the public key.
- [ ] Vault > a credential with a key > Export private key: it warns, asks for the master passphrase although the app is unlocked, and refuses a wrong one. Cancel anywhere saves nothing. The saved file logs in from another SSH client (`ssh -i`). Android with fingerprint unlock on: asks for the fingerprint, and for the passphrase if that is cancelled.
- [ ] Android: "RSA 4096 (older servers)" makes a key in a few seconds, and a server accepts it (`ssh-copy-id`, then log in).
- [ ] Auto-lock: set 1 minute, background the app for 2 minutes: locked on return, sessions still running.
- [ ] Biometric unlock on Android (fingerprint). Windows: there is no Windows Hello switch in Settings or on the unlock screen.
- [ ] Android fingerprint, every unlock: turn it on (it asks once), lock, unlock: asked. Background past auto-lock and come back five times: asked every time, never unlocked silently. Repeat with an SSH session open (the foreground service keeps the app alive).
- [ ] Android: force-stop the app, open it: asked again.
- [ ] Android: update the app over an older version, open it: asked for the fingerprint, and it unlocks. The switch in Settings is still on.
- [ ] Android: add a fingerprint in the phone's Settings, open the app: it says fingerprint unlock is off because the fingerprints changed, the passphrase works and is followed by an offer to turn it on again, and sync still works (its token was not touched).
- [ ] Android 12+: Settings > System > Backup (or a new-phone transfer) carries no SSH Sync data.
- [ ] Android: try a plain `http://` LAN sync server with the insecure switch on. Note whether Android blocks it.
- [ ] Android: with "Block screenshots everywhere" off, a screenshot and a screen recording work on every screen, terminal included. Turn it on: both are blocked and the app is blank in recents.
- [ ] Change the master passphrase; old one refused, new one works.
- [ ] Export a backup, erase the device, create a new vault, import the backup: everything returns.

## Sync
- [ ] On the server run `sshsync suggest-host --name Test --address 192.0.2.1 --user me`. Within a minute, or after Sync now, both devices show "1 new host" with the full address. Dismiss on one: gone on both. Suggest again and Add: the host is there on both, with no saved password. Suggest one with `--login` and the name of a saved login: it is already picked, and can be changed before Add.
- [ ] Telegram code: on device A enter only the server address, tap "Send code to Telegram"; the code arrives in Telegram naming the device; type it and Connect. A second tap within a minute still works; a fourth is refused as too many.
- [ ] Connect device A to the server. Add device B by QR and once more by typing the three values.
- [ ] Host added on A appears on B within about a minute, or at once with "Sync now".
- [ ] Host key trusted on A is not asked again on B.
- [ ] Both offline: change the nickname on both and a different field on each. Back online: other fields merge, the nickname shows a conflict card on both; "Use the other value" works.
- [ ] Delete on A removes on B.
- [ ] Stop the server: every screen still works, the Sync screen says Offline and lists pending changes; start it again and they upload.
- [ ] `http://` to a public address is refused; `http://` to a LAN address needs the explicit switch and shows a permanent warning.
- [ ] Revoke B from A: B shows "revoked", keeps its data, and stops syncing.
- [ ] Change the passphrase on A; after B syncs, B unlocks with the new one only.
- [ ] Restored server: back up the server database, add a host on A and sync, then restore the backup (server/README.md). A's next sync says the server went back to an older copy, and B then gets A's host.

## Home VPN (needs a WireGuard server at home)
- [ ] Settings > Home VPN > "Make a key here": the screen shows only a public key. Add it to the router, fill in the router's side, Save, turn it on.
- [ ] "Import a configuration" with a file, a QR code and the clipboard, each made by the router.
- [ ] Phone on mobile data, open a host at home by address: it connects, and the tab shows the VPN icon. No key icon in Android's status bar.
- [ ] The same host by its name at home, with the router as DNS server in the setup.
- [ ] The button in the header of the hosts page: tap it on and off; with a session open through the VPN it asks first.
- [ ] On the home Wi-Fi: it connects directly, without the VPN icon.
- [ ] Another app on mobile data (a browser) can't open an address at home.
- [ ] Session open through the VPN, switch from mobile data to another Wi-Fi and back: the session goes on, or reconnects by itself.
- [ ] Sync on mobile data with your own server at home: "Sync now" works.
- [ ] One setup on two devices: turn it on on the second; the first says so within about 15 seconds and stays off until you turn it on.
- [ ] Setups of their own on two devices: both connected at the same time.
- [ ] Another VPN app switched on (Android): both keep working.
- [ ] Windows: note whether Windows Firewall asks about SSH Sync the first time. It has to work after "Cancel" too.
- [ ] Remove the device on the router: the next connection says the home network didn't answer.

## Google Drive sync (after the Google Cloud setup in store/CHECKLIST.md)
- [ ] Phone A: Sync > Use Google Drive > pick an account. It connects; Sync shows "Google Drive" and Up to date.
- [ ] drive.google.com > Settings > Manage apps: SSH Sync is listed with hidden app data. Your own files are not touched.
- [ ] Device B (phone or Windows): "I already have a vault" > Google Drive > same account, sync key from A's Add device, passphrase. B has A's hosts.
- [ ] Same test with a different Google account on B: it says no vault was found, and nothing changes.
- [ ] Edit on both, offline merge and conflict, delete: as for the server above.
- [ ] Remove B from A: B shows revoked and keeps its data; A keeps syncing.
- [ ] Delete the hidden data in Drive's Manage apps: A says the Drive data was deleted; "Upload again" brings it back and B picks it up.
- [ ] "Delete SSH Sync data from Google Drive": the hidden data is gone; A stops syncing and keeps everything.
- [ ] Windows: the browser opens Google's page; after allowing it, the app connects. Restart the app: no new sign-in is asked.

## Windows install and window
- [ ] The installer from GitHub: Windows shows "Windows protected your PC" (it is not signed). More info > Run anyway installs it.
- [ ] Move and resize the window, close it, open it: same place and size. On a second monitor, then with that monitor unplugged: it opens on the one that is left.
- [ ] At 125% or 150% display scaling, and when dragged between monitors with different scaling, text stays sharp.
- [ ] Copy a password in the app, press Win+V: it is not in the history.
- [ ] Uninstall from Settings > Apps: it asks whether to delete the vault too. No, install again: the vault is there.

## Windows lock and updates
- [ ] Auto-lock 1 minute, window in front, no mouse or keyboard for 2 minutes: the vault locks; open sessions keep running.
- [ ] Press Win+L, sign back in: the vault is locked. With auto-lock set to Never it stays unlocked.
- [ ] Settings shows the version (the tag's, e.g. 0.1.0, not "dev"). "Check for updates" with nothing newer says you have the newest version.
- [ ] Once a newer windows-v release exists: start the app, it offers the update after unlock; Install downloads, closes the app, upgrades in place without questions and starts it again; vault, hosts and settings are unchanged; Settings shows the new version.
- [ ] Turn off "Check when the app starts": no offer on the next start; the Settings button still works.
- [ ] Offline: no error on start; the Settings button says it could not check.

## Import (Windows)
- [ ] "Import from PuTTY" brings in saved sessions and their `.ppk` keys.
- [ ] "Import ssh_config file" with your `~/.ssh/config`; importing twice adds nothing new.
