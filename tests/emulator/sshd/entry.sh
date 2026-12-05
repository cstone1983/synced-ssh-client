#!/bin/sh
# MARKER names this server, so a test can tell the jump host from the one
# behind it. A small web page on 127.0.0.1:8000 is the target for port
# forwarding tests.
echo "${MARKER:-OUTER}" > /etc/marker
ssh-keygen -A >/dev/null
python3 -m http.server 8000 --bind 127.0.0.1 --directory /srv/www >/dev/null 2>&1 &
exec /usr/sbin/sshd -D -e
