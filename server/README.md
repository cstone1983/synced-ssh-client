# sshsync server

The sync server for the synced SSH client. One vault, one user, a handful of
devices. It is **untrusted storage**: it keeps opaque encrypted blobs and hands
them back. It has no admin account and no web UI.

- Python 3.13, FastAPI, SQLite in WAL mode. One container, one volume.
- Everything it stores is in one file: `/data/sshsync.db`.

**Setting one up for yourself?** The step-by-step guide is
[Run your own sync server](https://cstone1983.github.io/synced-ssh-client/server.html)
(`store/site/server.html`). It uses the ready-made image and the compose files
in [`deploy/`](deploy/). This README is the reference behind it.

## What the server can and cannot see

It **can** see: record IDs (random UUIDs), the size of each encrypted blob,
when a record changed, which device pushed it, whether it is a tombstone,
device names and platforms, and client IP addresses.

It **cannot** see: hostnames, usernames, passwords, private keys, tags, record
types, or anything else inside a record. Records are encrypted on the device
before upload. The keyslot it stores is sealed under a sync key that never
reaches the server, so stealing the database gives nothing to brute-force.

**One exception, only if you use it:** a [suggested host](#suggested-hosts)
(a name, an address, a username and perhaps the name of a login, never a
password or key) is readable on the server from the moment you put it there
until you add or dismiss it in the app.

A hostile or broken server could still withhold changes, serve old ones, or
delete everything. It could also suggest a host, which does nothing until you
add it in the app. It cannot read or forge records. Keep your own backups.

Device tokens and enrollment codes are stored only as SHA-256 hashes, and are
never written to the log. The single exception is the enrollment code the
server prints for you on first start (and when you ask for one on the CLI). A
code requested from the app goes only to the webhook, never to the log.

## Quick start on a Linux VM

Needs Docker with the compose plugin.

**Ready-made image** (amd64 and arm64, published by
`.github/workflows/server-image.yml` as `ghcr.io/cstone1983/sshsync-server`):

```sh
mkdir sshsync && cd sshsync
curl -fsSLO https://cstone1983.github.io/synced-ssh-client/server/docker-compose.yml
docker compose up -d
docker compose logs server      # shows the first enrollment code
```

`deploy/docker-compose.yml` is that file; `deploy/docker-compose.caddy.yml`
adds Caddy with an automatic certificate for your own domain (set
`SSHSYNC_DOMAIN` in `.env`).

**Built from source:**

```sh
git clone https://github.com/cstone1983/synced-ssh-client && cd synced-ssh-client/server
docker compose up -d --build
docker compose logs server      # shows the first enrollment code
```

The log shows something like:

```
============================================================
 No device is enrolled yet.
 Enrollment code: ABCDE-FGHJK
 Single use, valid for 10 min 0 s.
============================================================
```

Type that code into the app on your first device (dashes, spaces and case do
not matter). If it expired before you used it, make a new one:

```sh
docker compose exec server sshsync enroll-code
```

Later devices are added from an already enrolled device (the app creates the
code and shows it as a QR code).

### Codes by Telegram (optional)

Instead of reading the log, a device can ask the server to send a code to you.
In the app, enter the server address and tap **Send code to Telegram**; type
the code that arrives and connect. The server never holds a Telegram token: it
POSTs to a webhook (for example an n8n workflow that owns the bot) and the
webhook sends the message. Set:

```yaml
environment:
  SSHSYNC_NOTIFY_URL: http://n8n:5678/webhook/<path>
  SSHSYNC_NOTIFY_KEY_FILE: /run/secrets/sshsync_notify_key   # or SSHSYNC_NOTIFY_KEY
```

The webhook gets `POST` JSON `{code, expires_minutes, device_name, platform,
ip}` with the key in the `X-Sshsync-Key` header, and must answer 2xx only once
the message is on its way. The device that asked never sees the code, the
answer is the same whatever devices exist, a code that could not be delivered
is deleted at once, and requests are limited to 3 a minute per address and 10
an hour in total. A second device that joins an existing vault still needs the
sync key, so the QR from an enrolled device stays the easy way for that.

By default the port is published on `127.0.0.1:8080` only. The server speaks
plain HTTP, and **the Android app only syncs over HTTPS**, so give it an
HTTPS address before pointing a device at it:

1. put a TLS reverse proxy in front of it (next section), or
2. use `tailscale serve`, which needs no domain and nothing public (section
   after that).

Plain HTTP is accepted only by the Windows app, only for LAN addresses, and
only with "Allow insecure LAN sync" switched on.

Check it is up: `curl http://127.0.0.1:8080/healthz` returns `{"status":"ok"}`.

### Without Docker

```sh
uv sync --no-dev
SSHSYNC_DB_PATH=./data/sshsync.db uv run uvicorn app.main:create_app --factory \
    --host 127.0.0.1 --port 8080 --workers 1 --no-proxy-headers --no-access-log
```

Always run exactly one worker: rate limits are counted in process memory.

## Reverse proxy with TLS

The proxy terminates TLS and forwards to `127.0.0.1:8080`. Request bodies can
be up to 8 MiB.

So that rate limits count per real client instead of per proxy, tell the
server which address the proxy connects from, in `docker-compose.yml`:

```yaml
SSHSYNC_TRUSTED_PROXIES: "172.16.0.0/12"
```

With the proxy on the Docker host, the container sees it as the Docker bridge
gateway, which is inside `172.16.0.0/12` on a default install. Check with
`docker network inspect server_default | grep Gateway` and narrow it to that
one address if you like. `X-Forwarded-For` from any other address is ignored.
If you leave the setting empty everything still works; all clients then share
one rate-limit bucket (the proxy's address).

### Caddy

```
sync.example.com {
    reverse_proxy 127.0.0.1:8080
    request_body {
        max_size 9MB
    }
}
```

Caddy gets and renews the certificate itself and sets `X-Forwarded-For`.

### nginx

```nginx
server {
    listen 443 ssl;
    http2 on;
    server_name sync.example.com;

    ssl_certificate     /etc/letsencrypt/live/sync.example.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/sync.example.com/privkey.pem;

    client_max_body_size 9m;

    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header X-Forwarded-Proto https;
    }
}
```

`X-Forwarded-For $remote_addr` (not `$proxy_add_x_forwarded_for`) makes nginx
overwrite whatever the client sent.

With a private CA or a self-signed certificate, pin the certificate's SHA-256
fingerprint in the app's sync setup.

## Not exposing it publicly: the app's own VPN, Tailscale, WireGuard or an SSH tunnel

You do not need a public reverse proxy at all.

**The app's own VPN (Android and Windows).** The app can speak WireGuard to
your router by itself, for its own connections only. Set up a WireGuard server
on the router, then Settings > Home VPN in the app. Sync goes through it when
the server's address or name belongs to the networks or names in that setup.
The address itself stays the one you use at home, with the same certificate.

**Tailscale (works on Android).** Install Tailscale on the server machine and
on each device, then let Tailscale terminate HTTPS with a real certificate for
the machine's `*.ts.net` name:

```sh
sudo tailscale serve --bg --https=443 http://127.0.0.1:8080
tailscale serve status          # shows https://<machine>.<tailnet>.ts.net
```

If it reports that HTTPS certificates are off, turn on MagicDNS and HTTPS
Certificates on the DNS page of the Tailscale admin console. `tailscale serve
reset` undoes it. Connections arrive from the host, so all clients share one
rate-limit bucket, which is fine for one person's devices.

**WireGuard for the whole device (Windows app only).** Run WireGuard on the VM or your router,
publish the port on the VM's WireGuard address only (for example
`"10.8.0.1:8080:8080"`), and use `http://10.8.0.1:8080` in the Windows app with
"Allow insecure LAN sync" switched on. Android refuses plain HTTP, so phones
need an HTTPS front end (a reverse proxy on the WireGuard address with your
own certificate, pinned in the app under Advanced, or Tailscale).

**SSH tunnel by hand (Windows app only).** Leave the port on `127.0.0.1:8080`
and forward it:

```sh
ssh -N -L 8080:127.0.0.1:8080 -p <port> you@jump.example.net
# then use http://127.0.0.1:8080 with "Allow insecure LAN sync"
```

(Use the sync VM's LAN address instead of `127.0.0.1` in `-L` if the jump host
is a different machine, and publish the port on that address in
`docker-compose.yml`.) The jump host should be a small dedicated VM: key-only
login, no root login, nothing else on it.

Payloads are end-to-end encrypted either way; what the transport protects is
the device token.

## Backups and restore

Everything is in the `sshsync-data` volume. The database runs in WAL mode, so
recent writes live in `sshsync.db-wal` next to the main file. **Do not copy
`sshsync.db` on its own while the server runs**: you can get a stale or
inconsistent copy. Use SQLite's online backup, which is safe while running:

```sh
# make a consistent snapshot inside the volume, then copy it out
docker compose exec server python -c "
import sqlite3
src = sqlite3.connect('/data/sshsync.db')
dst = sqlite3.connect('/data/backup.db')
src.backup(dst); dst.close(); src.close()"
docker compose cp server:/data/backup.db ./sshsync-$(date +%F).db
```

That is the same operation as `sqlite3 /data/sshsync.db ".backup /data/backup.db"`;
the image ships Python but not the `sqlite3` command-line tool. If you have
`sqlite3` on the host and the volume mounted there, the CLI form works too.

Alternatively stop the server and copy the files; when it has stopped cleanly
the WAL is folded back into the main file:

```sh
docker compose stop server
docker run --rm -v server_sshsync-data:/data -v "$PWD":/out busybox \
    sh -c 'cp /data/sshsync.db* /out/'
docker compose start server
```

(The volume is named `<compose project>_sshsync-data`, for example
`server_sshsync-data` when built from the repo or `sshsync_sshsync-data` in a
folder called `sshsync`; `docker volume ls` shows it. Use that name in the
commands here.)

**Restore:**

```sh
docker compose stop server
docker run --rm -v server_sshsync-data:/data -v "$PWD":/in busybox sh -c \
    'rm -f /data/sshsync.db-wal /data/sshsync.db-shm &&
     cp /in/sshsync-2026-01-01.db /data/sshsync.db && chown 10001:10001 /data/sshsync.db'
docker compose start server
```

Remove the old `-wal` and `-shm` files as shown: a leftover WAL must not be
applied to a different database file.

After restoring an *older* backup, devices that synced after it was taken hold
a newer cursor than the server, and the server will hand out sequence numbers
those devices think they have already seen. The app notices this on its next
sync (app builds from December 2026 on; see `went_back` below): it reads
everything again from the start and uploads whatever the server lost, and its
Sync screen says so. Older app builds don't notice; disconnect and reconnect
them.

A passphrase changed after the backup stays changed: devices put the current
passphrase-protected key back on the server (app builds from 22 December 2026
on). An older build goes back to the passphrase from the time of the backup.

The backup holds only ciphertext, device names and token hashes. It is still
worth keeping private. The app's own encrypted export is the backup that
restores onto a clean install without any server.

## Tokens, revoking devices, recovery

- **Rotate a token:** done from the app on the device itself
  (`POST /v1/devices/self/rotate-token`). The app makes the new token, saves it, then sends only its SHA-256
  (`{"token_hash": "<64 hex>"}`), so a lost reply cannot lock the device out: it just tries the saved new token.
  The old token stops working at once. Do this if a token may have leaked (for example
  after using plain HTTP on a network you do not trust).
- **Revoke a device:** from the device list in the app on any enrolled device
  (`DELETE /v1/devices/{id}`). The token dies immediately and the device gets `401 device_revoked`. Revoking
  stops future sync only. That device still has every secret it had already
  synced, so change the passwords and keys it knew.
- **Lost every device (or revoked them all):** the data is still on the
  server. Create a new code on the VM and enroll a new device with it:

  ```sh
  docker compose exec server sshsync enroll-code
  ```

  Restarting the server while no active device exists also prints a new code.
  You will still need your master passphrase and your sync key (recovery
  sheet) to decrypt anything. Without them the data cannot be recovered by
  anyone, including you. Then revoke the lost devices from the new one.
- Anyone who can run commands on the VM can enroll a device. That gives them
  ciphertext only, but protect the VM accordingly.

## Suggested hosts

Someone (or something, such as an assistant that runs commands on the VM) can
suggest a host for you to add, without a device token, your sync key or your
passphrase:

```sh
docker compose exec server sshsync suggest-host --name NAS --address 10.0.0.5 --port 22 --user admin
docker compose exec server sshsync suggest-host --name Web --address web.lan --login "Homelab key"
docker compose exec server sshsync suggested-hosts      # what is still waiting
docker compose exec server sshsync withdraw-host <id>   # take one back
```

The app shows it at the top of the host list after its next sync, with the
full address, and you tap **Add** or **Dismiss**. On Add the app writes the
host into your vault itself, encrypted like any other. Either way the
suggestion is deleted from the server and disappears on your other devices.

`--login` is the name of a login saved in the app. If a device has exactly
one by that name it is already picked, shown next to the address, and you can
change it before you tap Add. Otherwise the app asks you to pick. The server
only has the name; it isn't told whether there is such a login or which one
you chose.

- The list is **not encrypted**. It takes a name, an address, a port, a
  username and a login's name. Never put a password in any of them.
- Adding a host doesn't connect to it, and the first connection asks about
  its host key as always.
- Suggestions can only be made with this command on the server. There is no
  API call for it, so a device token can't make one.
- At most 50 wait at a time. The same address and username is listed once.
- A database backup taken while a host was waiting still holds it.
- Apps from before this feature ignore the list. Newer apps work with older
  servers, which have no list.

## Upgrading

```sh
# take a backup first (see above)
# ready-made image:
docker compose pull && docker compose up -d
# built from source:
git pull && docker compose up -d --build

docker compose logs --tail 20 server
```

To stay on a version, replace `:latest` in the compose file with a release
number such as `:0.1` or `:0.1.0`.

The database file is kept; the volume is not touched by a rebuild. To go back,
check out the previous version and rebuild, restoring the backup if the newer
version changed the schema (release notes will say so).

## Configuration

| Variable | Default | Meaning |
|---|---|---|
| `SSHSYNC_DB_PATH` | `/data/sshsync.db` | SQLite database file. Its directory must be writable (WAL files are created beside it). |
| `SSHSYNC_TRUSTED_PROXIES` | empty | Comma-separated IPs/CIDRs of reverse proxies. `X-Forwarded-For` is used for rate-limit keying only when the connection comes from one of them. |
| `SSHSYNC_RATE_LIMIT` | `on` | `on` or `off`. Leave on outside of tests. |
| `SSHSYNC_CODE_TTL_SECONDS` | `600` | Lifetime of an enrollment code. |
| `SSHSYNC_NOTIFY_URL` | empty | Webhook that delivers requested enrollment codes (see "Codes by Telegram"). Empty = code requests are off. |
| `SSHSYNC_NOTIFY_KEY` / `SSHSYNC_NOTIFY_KEY_FILE` | empty | Shared key sent in `X-Sshsync-Key`; the `_FILE` form reads it from a file. Required with the URL. |
| `SSHSYNC_LOG_LEVEL` | `INFO` | `DEBUG`, `INFO`, `WARNING` or `ERROR`. `WARNING` hides the per-request lines. |

Rate limits (per minute): 5 enrollment attempts per IP, 10 failed
authentications per IP, 600 authenticated requests per device. Over the limit
the answer is `429` with `Retry-After: 60`.

Fixed limits: request body 8 MiB, 500 changes per push, 256 KiB per record
blob, 16 KiB for the keyslot, 500 changes per pull page.

## Logs

One line per request: method, path, status, device ID, request ID, bytes in
and out, duration. No bodies, query strings, headers, tokens, codes or blobs.
Every response carries `X-Request-Id`; quote it to find the matching line.

```
2026-11-21 14:44:01,502 INFO POST /v1/push 200 device=79a0… request_id=3eb3… in=106 out=92 ms=9
```

## API summary

All JSON. Blobs are standard base64. Errors are
`{"error": {"code": "...", "message": "..."}}`. Every response has
`X-Request-Id` and `X-Server-Time` (unix ms).

| Endpoint | Auth | Purpose |
|---|---|---|
| `GET /healthz` | none | liveness |
| `POST /v1/enroll` | one-time code | enroll a device, returns its token once |
| `POST /v1/enrollment-codes` | device | create a single-use code |
| `POST /v1/enrollment-codes/request` | none | body `{device_name, platform}`: send a single-use code to the owner through the webhook (`202`; `404 not_available` when no webhook is set) |
| `GET` / `PUT /v1/keyslot` | device | sealed keyslot, versioned |
| `POST /v1/push` | device | batch of changes, accepted or rejected per item |
| `GET /v1/pull?since=&limit=&check_id=&check_seq=` | device | changes after a cursor, plus `head` (latest change number) and `went_back` (the server no longer has record `check_id` at `check_seq` or later, or `since` is past `head`: it was restored from an older backup) |
| `GET /v1/devices` | device | list devices |
| `DELETE /v1/devices/{id}` | device | revoke a device |
| `POST /v1/devices/self/rotate-token` | device | body `{token_hash}` (client-made token; repeat is harmless), old one dies. Without a body the server makes the token and returns it |
| `GET /v1/suggested-hosts` | device | hosts waiting to be added or dismissed: `{hosts: [{id, name, hostname, port, username, login, created_at}]}` |
| `DELETE /v1/suggested-hosts/{id}` | device | it was added or dismissed; `{removed: false}` when another device was first |
| `GET /v1/status` | device | server time, record count, cursor |

## Development

```sh
uv sync
uv run pytest
```

Layout: `app/main.py` (factory, bootstrap), `routes.py` (endpoints),
`db.py` (tables, transactions), `security.py` (tokens, codes, rate limiter),
`middleware.py` (request IDs, body cap, logging, 500s), `schemas.py`,
`errors.py`, `config.py`, `suggestions.py` (hosts waiting to be added),
`cli.py`.
