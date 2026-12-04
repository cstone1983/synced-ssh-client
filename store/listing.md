# Store listing

Paste into Play Console > Grow users > Store presence > Main store listing.
Limits: name 30 characters, short description 80, full description 4000.
Plain text only: Play shows no Markdown, so keep the bullets as "•".

Two versions of the full description: **v1** is for the first closed-test
upload (the app as it is today). **v2** replaces it once Google Drive sync and
SSH Sync Pro are in the build, because a listing may only describe what the
app actually does.

## App name (30 characters, Play's limit)

```
SSH Sync: Encrypted SSH Client
```

The app is called SSH Sync (decided). The words after the colon are a draft
store title for search; the bare `SSH Sync` (8) also works. The name on the
phone's home screen stays "SSH Sync" either way.

## Short description (75 characters)

```
Private SSH client with keys, port forwards, jump hosts and encrypted sync.
```

## Full description, v1 (first upload)

```
SSH Sync is a fast, private SSH client for your phone, built for people who look after their own servers, homelabs and Raspberry Pis.

No account, no ads, no analytics, no tracking. Your hosts and keys live in an encrypted vault on your device, and if you sync them, they are encrypted before they leave it.

TERMINAL THAT WORKS ON A PHONE
• Full-colour terminal for htop, vim, tmux and friends
• Extra keys row: Ctrl, Alt, Esc, Tab, arrows, Home/End, PgUp/PgDn
• Several sessions as tabs; sessions stay connected in the background
• Reconnect with one tap, or automatically when the network comes back
• Pinch to zoom, tap links to open them, copy and paste

KEYS AND SECURITY
• Generate Ed25519 and RSA keys, and install a key on a server in one step
• Import OpenSSH and PuTTY (.ppk) keys, encrypted or not
• Host key checking: trust on first use, and a clear warning if a host key changes
• Master passphrase (Argon2id) with optional fingerprint unlock and auto-lock
• Screenshots blocked on the vault and credential screens
• Encrypted backup file you can restore on a new phone

FOR REAL SERVER WORK
• Jump hosts (ProxyJump) for servers behind a bastion
• Local, remote and SOCKS port forwarding
• Keyboard-interactive and two-factor prompts
• Quick connect with user@host:port, and ssh_config import

SYNC THAT CANNOT READ YOUR DATA
Sync your hosts, keys and trusted host keys between your phone and the SSH Sync app for Windows through a small sync server you run yourself (Docker). Every record is encrypted and padded on your device; the server only ever stores ciphertext and cannot see hostnames, usernames or anything else. Everything keeps working offline, and edits made on two devices at once are merged field by field, with any clash shown to you instead of silently lost.

OPEN AND HONEST
SSH Sync's source code is public. The app talks only to the servers you connect to and the sync server you choose.
```

## Full description, v2 (once Drive sync and Pro ship)

Replace the "SYNC THAT CANNOT READ YOUR DATA" section with:

```
SYNC THAT CANNOT READ YOUR DATA (SSH Sync Pro)
Keep your hosts, keys and trusted host keys in step between your phones, tablets and Windows PC. Use your own Google Drive, with nothing to set up, or your own sync server. Either way every record is encrypted and padded on your device before it leaves, so Google, your server and we only ever see ciphertext. Everything keeps working offline, and edits made on two devices at once are merged field by field, with any clash shown to you instead of silently lost.

FREE AND PRO
Free, with no time limit: unlimited hosts, the terminal, key generation and import, port forwarding, jump hosts and encrypted backups.
SSH Sync Pro adds sync between devices and Pro extras, as a monthly or yearly subscription or a one-time lifetime unlock.
```

## Keywords to weave in

Play has no keyword field; it reads the description. Use these naturally,
once or twice each, never as a list (keyword stuffing is against Play
policy): SSH client, SSH terminal, terminal emulator, SSH keys, Ed25519,
port forwarding, SOCKS proxy, jump host, ProxyJump, tmux, homelab,
Raspberry Pi, self-hosted, server admin, sysadmin, PuTTY, OpenSSH,
end-to-end encrypted, sync, Windows.

Do not name Termius or other apps in the listing. Play's metadata policy
treats references to other apps or brands as misleading unless you have
permission, and "Termius alternative" is a common reason for rejection.
"Private", "no account" and "end-to-end encrypted sync" make the same point.

## Category and contact

- App category: **Tools** (alternatives: Productivity).
- Tags: pick from Play's list, e.g. "Terminal", "Remote access", "Developer tools" if offered.
- Contact email: required and shown publicly; a separate address for the app is a good idea.
- Website: https://cstone1983.github.io/synced-ssh-client/
- Privacy policy: https://cstone1983.github.io/synced-ssh-client/privacy.html
