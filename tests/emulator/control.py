#!/usr/bin/env python3
"""Control server for the emulator test, run on the CI runner.

The app under test reaches it at http://10.0.2.2:9100 (the emulator's name
for the runner). It lets the test do what a person would do at the server:
read an enrollment code from the server, receive the "Telegram" message the
sync server sends, stop and start servers, change a server's host key, and
look at files on the SSH server.

It also stands in for the n8n webhook that normally forwards enrollment
codes to Telegram: the sync server POSTs to /notify and the test reads the
code back from /telegram.

Only for a throwaway CI runner: it runs commands in the test containers.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

NOTIFY_KEY = "emulator-test-notify-key"
CODE_RE = re.compile(r"\b([A-HJKMNP-Z2-9]{5}-[A-HJKMNP-Z2-9]{5})\b")
CONTAINERS = {"sshd-test", "inner-test", "sshsync-test"}
STATE = {"telegram": [], "log": []}
LOCK = threading.RLock()
FILES = Path(sys.argv[2]) if len(sys.argv) > 2 else Path(".")
# Screenshots and step reports the test uploads, one folder per suite.
REPORTS = Path(sys.argv[3]) if len(sys.argv) > 3 else Path("reports")
SAFE = re.compile(r"[^A-Za-z0-9._-]")


def adb_path() -> str:
    for base in (os.environ.get("ANDROID_HOME"), os.environ.get("ANDROID_SDK_ROOT")):
        if base and Path(base, "platform-tools", "adb").exists():
            return str(Path(base, "platform-tools", "adb"))
    return shutil.which("adb") or "adb"


def adb(*args: str, timeout: int = 60) -> subprocess.CompletedProcess:
    return subprocess.run([adb_path(), *args], capture_output=True, timeout=timeout)


BOUNDS = re.compile(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]")
NODE = re.compile(r"<node [^>]*>")
ATTR = re.compile(r'(\w[\w-]*)="([^"]*)"')


def ui_nodes() -> list[dict]:
    """Everything on screen as uiautomator sees it (text, description, bounds)."""
    for _ in range(4):
        adb("shell", "uiautomator", "dump", "/sdcard/ui.xml", timeout=40)
        r = adb("shell", "cat", "/sdcard/ui.xml")
        xml = r.stdout.decode(errors="replace")
        if "<node" in xml:
            out = []
            for n in NODE.findall(xml):
                a = dict(ATTR.findall(n))
                b = BOUNDS.match(a.get("bounds", ""))
                out.append({"text": a.get("text", ""), "desc": a.get("content-desc", ""),
                            "pkg": a.get("package", ""), "click": a.get("clickable") == "true",
                            "bounds": [int(x) for x in b.groups()] if b else None})
            return out
        time.sleep(1.5)
    return []


def sh(*args: str, timeout: int = 60) -> subprocess.CompletedProcess:
    return subprocess.run(list(args), capture_output=True, text=True, timeout=timeout)


def wait_port(container: str, port: int, seconds: int = 30) -> bool:
    for _ in range(seconds * 2):
        r = sh("docker", "exec", container, "sh", "-c",
               f"python3 -c \"import socket;socket.create_connection(('127.0.0.1',{port}),1)\"")
        if r.returncode == 0:
            return True
        time.sleep(0.5)
    return False


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):  # noqa: N802 - keep the CI log short
        with LOCK:
            STATE["log"].append(f"{time.strftime('%H:%M:%S')} {self.command} {self.path}")

    def _send(self, code: int, body: object) -> None:
        data = (body if isinstance(body, str) else json.dumps(body)).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json" if not isinstance(body, str) else "text/plain")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _body(self) -> bytes:
        if "chunked" in (self.headers.get("Transfer-Encoding") or "").lower():
            # Dart's HttpClient sends chunked bodies unless told the length.
            out = b""
            while True:
                size = int(self.rfile.readline().split(b";")[0].strip() or b"0", 16)
                if size == 0:
                    while self.rfile.readline() not in (b"\r\n", b"\n", b""):
                        pass
                    return out
                out += self.rfile.read(size)
                self.rfile.readline()
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    def do_GET(self):  # noqa: N802
        if self.path == "/health":
            return self._send(200, {"ok": True})
        if self.path == "/telegram":
            with LOCK:
                return self._send(200, {"codes": [m.get("code") for m in STATE["telegram"]], "messages": STATE["telegram"]})
        if self.path == "/bootstrap-code":
            r = sh("docker", "logs", "sshsync-test")
            m = CODE_RE.findall(r.stdout + r.stderr)
            return self._send(200 if m else 500, {"code": m[0] if m else None})
        if self.path == "/enroll-code":
            r = sh("docker", "exec", "sshsync-test", "sshsync", "enroll-code")
            m = CODE_RE.search(r.stdout + r.stderr)
            return self._send(200 if m else 500, {"code": m.group(1) if m else None, "out": r.stdout + r.stderr})
        if self.path.startswith("/file/"):
            # Test material made by the workflow (an encrypted key, say).
            p = FILES / Path(self.path[len("/file/"):]).name
            if not p.is_file():
                return self._send(404, {"error": "no such file"})
            return self._send(200, p.read_text())
        if self.path == "/ui/nodes":
            return self._send(200, {"nodes": ui_nodes()})
        if self.path == "/log":
            with LOCK:
                return self._send(200, {"log": STATE["log"][-200:]})
        return self._send(404, {"error": "unknown"})

    def do_POST(self):  # noqa: N802
        body = self._body()
        if self.path == "/notify":
            if self.headers.get("X-Sshsync-Key") != NOTIFY_KEY:
                return self._send(403, {"error": "bad key"})
            with LOCK:
                STATE["telegram"].append(json.loads(body or b"{}"))
            return self._send(200, {"ok": True})
        m = re.fullmatch(r"/upload/([\w-]+)/([\w.-]+)", self.path)
        if m:
            d = REPORTS / m.group(1) / ("shots" if m.group(2).endswith(".png") else "")
            d.mkdir(parents=True, exist_ok=True)
            (d / SAFE.sub("_", m.group(2))).write_bytes(body)
            return self._send(200, {"ok": True})
        if self.path == "/adb":
            # The test asks for what a person does with the phone itself:
            # rotate it, press Home, open recents, use a hardware keyboard.
            args = [str(a) for a in json.loads(body or b"[]")]
            r = adb(*args)
            return self._send(200, {"code": r.returncode, "out": r.stdout.decode(errors="replace"),
                                    "err": r.stderr.decode(errors="replace")})
        m = re.fullmatch(r"/screencap/([\w-]+)/([\w.-]+)", self.path)
        if m:
            # A system screenshot: shows what Flutter can't draw (system
            # dialogs, notifications, the browser). Black on FLAG_SECURE screens.
            r = adb("exec-out", "screencap", "-p")
            d = REPORTS / m.group(1) / "shots"
            d.mkdir(parents=True, exist_ok=True)
            (d / SAFE.sub("_", m.group(2))).write_bytes(r.stdout)
            return self._send(200 if r.returncode == 0 else 500, {"ok": r.returncode == 0})
        if self.path == "/ui/tap":
            # Taps the first node whose text or description is the body.
            want = body.decode().strip().lower()
            nodes = ui_nodes()
            for exact in (True, False):
                for n in nodes:
                    hay = [n["text"].lower(), n["desc"].lower()]
                    if n["bounds"] and any((h == want) if exact else (want in h) for h in hay if h):
                        x1, y1, x2, y2 = n["bounds"]
                        adb("shell", "input", "tap", str((x1 + x2) // 2), str((y1 + y2) // 2))
                        return self._send(200, {"tapped": True, "node": n})
            return self._send(200, {"tapped": False, "texts": [n["text"] or n["desc"] for n in nodes if n["text"] or n["desc"]]})
        m = re.fullmatch(r"/docker/(stop|start|restart)/([\w-]+)", self.path)
        if m and m.group(2) in CONTAINERS:
            r = sh("docker", m.group(1), m.group(2))
            ok = r.returncode == 0
            if ok and m.group(1) != "stop":
                ok = wait_port(m.group(2), 8443 if m.group(2) == "sshsync-test" else 22)
            return self._send(200 if ok else 500, {"ok": ok, "out": r.stdout + r.stderr})
        m = re.fullmatch(r"/exec/([\w-]+)", self.path)
        if m and m.group(1) in CONTAINERS:
            user = self.headers.get("X-User", "root")
            r = sh("docker", "exec", "-u", user, m.group(1), "sh", "-c", body.decode())
            return self._send(200, {"code": r.returncode, "out": r.stdout, "err": r.stderr})
        if self.path == "/sshd/rotate-hostkey":
            # A reinstalled server, or someone in the middle: new host keys.
            r = sh("docker", "exec", "sshd-test", "sh", "-c", "rm -f /etc/ssh/ssh_host_* && ssh-keygen -A")
            sh("docker", "restart", "sshd-test")
            ok = r.returncode == 0 and wait_port("sshd-test", 22)
            return self._send(200 if ok else 500, {"ok": ok, "err": r.stderr})
        return self._send(404, {"error": "unknown"})


def main() -> None:
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 9100
    srv = ThreadingHTTPServer(("0.0.0.0", port), Handler)
    print(f"control server on :{port}", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
