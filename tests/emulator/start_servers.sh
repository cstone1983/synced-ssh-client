#!/usr/bin/env bash
# Starts the throwaway servers the emulator test talks to, on the CI runner:
#   sshd-test     SSH server on :2222 (user tester), also the jump host
#   inner-test    SSH server reachable only through sshd-test, as "inner"
#   sshsync-test  the real sync server from server/, HTTPS on :8443 with a
#                 self-signed certificate (Android allows HTTPS only)
#   control.py    :9100, see control.py
#   testhome      the far end of the home VPN: UDP :51820, control :9200
# Writes $OUT/env with SYNC_PIN, the certificate's SHA-256 for the app.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
OUT="${OUT:-$here/out}"
mkdir -p "$OUT/files" "$OUT/tls"

docker build -q -t sshd-test "$here/sshd" >/dev/null
docker build -q -t sshsync-server "$repo/server" >/dev/null
docker network create sshnet >/dev/null 2>&1 || true

docker rm -f sshd-test inner-test sshsync-test >/dev/null 2>&1 || true
docker run -d --name sshd-test --hostname outer --network sshnet -p 2222:22 -e MARKER=OUTER sshd-test >/dev/null
docker run -d --name inner-test --hostname inner --network sshnet --network-alias inner -e MARKER=INNER sshd-test >/dev/null

# A key with a passphrase, as someone would bring from their PC. The test
# pastes it into the app; its public half is on the server already.
# And one without a passphrase.
rm -f "$OUT/files/id_test" "$OUT/files/id_test.pub" "$OUT/files/id_plain" "$OUT/files/id_plain.pub"
ssh-keygen -q -t ed25519 -N 'Key-Pass-456' -C 'pasted@ci' -f "$OUT/files/id_test"
ssh-keygen -q -t ed25519 -N '' -C 'plain@ci' -f "$OUT/files/id_plain"
for c in sshd-test inner-test; do
  docker exec "$c" sh -c "install -d -m 700 -o tester -g tester /home/tester/.ssh"
  cat "$OUT/files/id_test.pub" "$OUT/files/id_plain.pub" | docker exec -i "$c" sh -c "cat >> /home/tester/.ssh/authorized_keys && chown tester:tester /home/tester/.ssh/authorized_keys && chmod 600 /home/tester/.ssh/authorized_keys"
done

# Self-signed certificate for 10.0.2.2, the runner as the emulator sees it.
openssl req -x509 -newkey rsa:2048 -nodes -days 3 -subj "/CN=sshsync-test" \
  -addext "subjectAltName=IP:10.0.2.2,IP:127.0.0.1,DNS:localhost" \
  -keyout "$OUT/tls/key.pem" -out "$OUT/tls/cert.pem" 2>/dev/null
chmod 644 "$OUT/tls/key.pem" "$OUT/tls/cert.pem"
pin="$(openssl x509 -in "$OUT/tls/cert.pem" -outform der | sha256sum | cut -d' ' -f1)"

docker run -d --name sshsync-test -p 8443:8443 \
  --add-host=host.docker.internal:host-gateway \
  -v "$OUT/tls:/tls:ro" \
  -e SSHSYNC_NOTIFY_URL=http://host.docker.internal:9100/notify \
  -e SSHSYNC_NOTIFY_KEY=emulator-test-notify-key \
  sshsync-server \
  uvicorn app.main:create_app --factory --host 0.0.0.0 --port 8443 --workers 1 \
  --no-proxy-headers --no-access-log --ssl-keyfile /tls/key.pem --ssl-certfile /tls/cert.pem >/dev/null

pkill -f "tests/emulator/control.py" 2>/dev/null || true
nohup python3 "$here/control.py" 9100 "$OUT/files" "$OUT/reports" > "$OUT/control.log" 2>&1 &

for i in $(seq 1 60); do
  if curl -sk https://127.0.0.1:8443/healthz >/dev/null && curl -s http://127.0.0.1:9100/health >/dev/null \
     && nc -z 127.0.0.1 2222; then break; fi
  sleep 1
done
curl -sk https://127.0.0.1:8443/healthz
curl -s http://127.0.0.1:9100/health
nc -z 127.0.0.1 2222
curl -sf http://127.0.0.1:9100/bootstrap-code >/dev/null || { docker logs sshsync-test; exit 1; }

# The home network at the far end of the VPN, with the SSH server in it.
(cd "$repo/packages/homevpn/go" && go build -o "$OUT/testhome" ./testhome)
pkill -f "$OUT/testhome" 2>/dev/null || true
nohup "$OUT/testhome" -udp 51820 -control 127.0.0.1:9200 -map 22=127.0.0.1:2222 > "$OUT/testhome.log" 2>&1 &
curl -s --retry 20 --retry-connrefused --retry-delay 1 http://127.0.0.1:9200/info

echo "SYNC_PIN=$pin" > "$OUT/env"
echo "Servers up. Sync certificate SHA-256: $pin"
