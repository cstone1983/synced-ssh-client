#!/usr/bin/env python3
"""Fingerprint unlock across a real app update, on an emulator.

Installs an older release build, turns fingerprint unlock on, installs a newer
one over it the way a store does, and unlocks. Drives the release app through
Android's own screens (uiautomator) and the emulator's virtual fingerprint
sensor, so the system prompt, the Keystore and the installer are the real
ones. Needs an emulator image that allows `adb root`.

usage: fingerprint_update.py OLD.apk NEW.apk OUT_DIR
Both files must be signed with the same key.
"""

from __future__ import annotations

import hashlib
import re
import sqlite3
import subprocess
import sys
import time
import traceback
import xml.etree.ElementTree as ET
from pathlib import Path

PKG = "dev.sshsync.sshsync.dev"
PIN = "2468"
PASS = "correct-horse-battery-9"
PROMPT = "Unlock vault"

old_apk, new_apk, out = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
out.mkdir(parents=True, exist_ok=True)


def sh(*a: str, timeout: int = 90) -> str:
    try:
        r = subprocess.run(["adb", *a], capture_output=True, timeout=timeout)
        return (r.stdout + r.stderr).decode(errors="replace")
    except subprocess.TimeoutExpired:
        return "TIMEOUT"


def shell(cmd: str, timeout: int = 90) -> str:
    return sh("shell", cmd, timeout=timeout)


def say(*a: object) -> None:
    print(time.strftime("%H:%M:%S"), *a, flush=True)


# ------------------------------------------------------------------- screen


class Node:
    def __init__(self, e: ET.Element):
        self.text = e.get("text") or ""
        self.desc = e.get("content-desc") or ""
        self.hint = e.get("hint") or ""
        self.cls = e.get("class") or ""
        self.pkg = e.get("package") or ""
        self.id = e.get("resource-id") or ""
        self.enabled = e.get("enabled") == "true"
        self.checked = e.get("checked") == "true"
        b = [int(x) for x in re.findall(r"-?\d+", e.get("bounds") or "0 0 0 0")]
        self.x, self.y = (b[0] + b[2]) // 2, (b[1] + b[3]) // 2
        self.bounds = b

    @property
    def label(self) -> str:
        return " ".join(x for x in (self.text, self.desc, self.hint) if x)


def screen() -> list[Node]:
    """What is on the screen. Empty while something on it keeps moving."""
    shell("rm -f /sdcard/ui.xml")
    shell("uiautomator dump /sdcard/ui.xml", timeout=40)
    x = sh("exec-out", "cat", "/sdcard/ui.xml")
    i = x.find("<?xml")
    if i < 0:
        return []
    try:
        return [Node(e) for e in ET.fromstring(x[i:].strip()).iter("node")]
    except ET.ParseError:
        return []


def labels(nodes: list[Node]) -> list[str]:
    return [n.label for n in nodes if n.label]


def find(nodes: list[Node], what: str, exact: bool = False) -> Node | None:
    for n in nodes:
        for t in (n.text, n.desc, n.hint):
            if (t.strip().lower() == what.lower()) if exact else (what.lower() in t.lower()):
                return n
    return None


def tap(n: Node) -> None:
    shell(f"input tap {n.x} {n.y}")


def wait(what: list[str] | str, seconds: float = 30, exact: bool = False) -> tuple[str, list[Node]]:
    """Waits until one of the texts is on the screen; returns which."""
    whats = [what] if isinstance(what, str) else what
    end = time.time() + seconds
    nodes: list[Node] = []
    while time.time() < end:
        nodes = screen() or nodes
        for w in whats:
            if find(nodes, w, exact):
                return w, nodes
        time.sleep(0.7)
    return "", nodes


def press(what: str, seconds: float = 20, exact: bool = False) -> None:
    got, nodes = wait(what, seconds, exact)
    if not got:
        raise AssertionError(f"no {what!r} on the screen: {labels(nodes)}")
    tap(find(nodes, what, exact))  # type: ignore[arg-type]


def shot(name: str) -> None:
    f = out / f"{name}.png"
    f.write_bytes(subprocess.run(["adb", "exec-out", "screencap", "-p"], capture_output=True).stdout)
    try:  # small copy in the log
        import base64, io
        from PIL import Image
        im = Image.open(f).convert("RGB")
        im.thumbnail((260, 580))
        b = io.BytesIO()
        im.save(b, "JPEG", quality=45)
        print(f"THUMB {name} {base64.b64encode(b.getvalue()).decode()}", flush=True)
    except Exception as e:  # noqa: BLE001
        print("no thumb", e)


def top() -> str:
    m = re.search(r"topResumedActivity=.*? (\S+/\S+)", shell("dumpsys activity activities"))
    return m.group(1) if m else ""


def finger(i: int = 1) -> None:
    sh("emu", "finger", "touch", str(i))
    time.sleep(0.4)
    sh("emu", "finger", "remove")


# ------------------------------------------------------------------- the app


def state() -> dict[str, str]:
    """What the app has stored: the switch, and hashes of the sealed key."""
    d = f"/data/data/{PKG}"
    r: dict[str, str] = {}
    for name in ("sshsync_bio", "FlutterSecureKeyStorage:sshsync_bio", "FlutterSecureStorageConfiguration:sshsync_bio"):
        x = shell(f"cat '{d}/shared_prefs/{name}.xml' 2>/dev/null")
        for k, v in re.findall(r'<string name="([^"]+)">([^<]*)</string>', x):
            short = {"KeyStoreIV1": "iv", "BVGhp": "app key"}.get(k[:11] if k.startswith("Key") else k[:5], k[-14:])
            r[short] = v if "Algorithm" in k else hashlib.sha256(v.encode()).hexdigest()[:8]
    for ext in ("", "-wal", "-shm"):
        p = out / f"db{ext}"
        p.unlink(missing_ok=True)
        sh("pull", f"{d}/files/sshsync.db{ext}", str(p))
    try:
        db = sqlite3.connect(out / "db")
        r["switch"] = str((db.execute("SELECT value FROM kv WHERE key='biometric'").fetchone() or ["off"])[0])
        db.close()
    except sqlite3.Error as e:
        r["switch"] = f"? {e}"
    ks = shell("cmd appops 2>/dev/null >/dev/null; dumpsys package " + PKG + " | grep -E 'versionName|versionCode|lastUpdateTime|firstInstallTime'")
    r["version"] = " ".join(ks.split())
    return r


def logs(clear: bool = False) -> str:
    x = shell("logcat -d -v time FlutterSecureStorage:V FlutterSecureStoragePlugin:V AESCipher23:V LegacyNamespaceKeyRecovery:V keystore2:W AndroidRuntime:E *:S", timeout=60)
    if clear:
        shell("logcat -c")
    return "\n".join(l for l in x.splitlines() if "beginning of" not in l)[-6000:]


def start() -> None:
    """Opens the app; again if the launcher took the screen back meanwhile."""
    for _ in range(3):
        r = shell(f"am start -W -n {PKG}/dev.sshsync.sshsync.MainActivity")
        time.sleep(1.5)
        if PKG in top():
            return
        say("the app is not in front:", " ".join(r.split())[-300:], "| top:", top())
        say(shell("logcat -d -b crash | tail -40"))


def unlock_now(name: str, touch: int | None = 1, seconds: float = 30) -> str:
    """On the unlock screen: was the finger asked for, and did it open?"""
    got, nodes = wait([PROMPT, "New host", "Vault locked"], seconds)
    if got == "Vault locked":
        # The prompt comes a moment after the screen.
        got2, nodes = wait([PROMPT, "New host"], 6)
        got = got2 or got
    if got == PROMPT and touch is not None:
        shot(f"{name}-prompt")
        finger(touch)
        got2, nodes = wait(["New host", "Vault locked"], 20)
        got = f"asked, then {'unlocked' if got2 == 'New host' else 'still locked: ' + ' | '.join(labels(nodes))[:300]}"
    elif got == PROMPT:
        got = "asked"
    elif got == "New host":
        got = "unlocked without asking"
    else:
        got = f"not asked: {' | '.join(labels(nodes))[:300]}"
    shot(name)
    return got


def lock_now() -> None:
    press("Lock now")


def set_up_phone() -> None:
    say(sh("root"))
    time.sleep(3)
    sh("wait-for-device")
    shell("svc power stayon true; settings put system screen_off_timeout 1800000; settings put global hide_error_dialogs 1")
    for _ in range(20):  # the first minute after a boot is slow
        nodes = screen()
        w = find(nodes, "Wait", exact=True)
        if w:
            tap(w)
        elif nodes:
            break
        time.sleep(3)
    say(shell(f"locksettings set-pin {PIN}"))
    enroll(1)


def fingers_enrolled() -> int:
    x = shell("dumpsys fingerprint")
    m = re.findall(r'"count":\s*(\d+)', x)
    return max([int(i) for i in m] or [0])


def enroll(i: int) -> None:
    """Adds a fingerprint through the phone's own Settings."""
    before = fingers_enrolled()
    shell("input keyevent KEYCODE_WAKEUP; wm dismiss-keyguard")
    shell("am start -a android.settings.FINGERPRINT_ENROLL" if before == 0 else "am start -a android.settings.SECURITY_SETTINGS")
    end = time.time() + 240
    typed = False
    seen: list[str] = []
    blind = 0
    w, h = [int(x) for x in re.findall(r"(\d+)x(\d+)", shell("wm size"))[-1]]
    while time.time() < end:
        nodes = screen()
        ls = labels(nodes)
        if not nodes:
            # These pages play a drawing that never rests, so their text
            # can't be read. Their main button is at the bottom right.
            t = top()
            say("enrol, moving page:", t)
            if blind < 12:
                shot(f"enrol-{i}-{blind}")
            blind += 1
            if fingers_enrolled() > before:
                break
            if "Enrolling" in t:
                finger(i)
            elif blind % 2:
                shell(f"input swipe {w // 2} {h * 3 // 4} {w // 2} {h // 4} 200")
                shell(f"input tap {w * 83 // 100} {h * 93 // 100}")
            continue
        if ls != seen:
            say("enrol:", " | ".join(ls)[:260])
            seen = ls
        if fingers_enrolled() > before:
            break
        field = next((n for n in nodes if n.cls.endswith("EditText")), None)
        if field and not typed:
            tap(field)
            shell(f"input text {PIN}; input keyevent KEYCODE_ENTER")
            typed = True
            time.sleep(2)
            continue
        for b in ("Wait", "Add fingerprint", "Add another", "Fingerprint Unlock", "Fingerprint", "Device unlock", "Face & Fingerprint Unlock", "I agree", "Agree", "More", "Next", "Start", "Continue"):
            n = find(nodes, b, exact=True)
            if n and n.enabled:
                tap(n)
                time.sleep(1.2)
                break
        else:
            finger(i)
            time.sleep(0.6)
    shot(f"enrolled-{i}")
    say("fingerprints on the phone:", fingers_enrolled())
    for _ in range(4):
        shell("input keyevent KEYCODE_HOME")
    if fingers_enrolled() <= before:
        raise AssertionError("could not add a fingerprint")


def make_vault() -> None:
    shell(f"pm grant {PKG} android.permission.POST_NOTIFICATIONS")
    start()
    got, nodes = wait("Create your vault", 60)
    assert got, labels(nodes)
    fields = [n for n in nodes if n.cls.endswith("EditText")]
    tap(fields[0])
    shell(f"input text {PASS}")
    shell("input keyevent KEYCODE_BACK")
    fields = [n for n in wait("Create your vault")[1] if n.cls.endswith("EditText")]
    tap(fields[1])
    shell(f"input text {PASS}")
    shell("input keyevent KEYCODE_BACK")
    press("I understand it cannot be recovered")
    shell("input swipe 500 1600 500 600")
    press("Create vault", exact=True)
    got, nodes = wait("New host", 60)
    shot("vault")
    assert got, labels(nodes)


def switch_on(cancel_first: bool = False) -> None:
    press("Settings", exact=True)
    for _ in range(8):
        nodes = screen()
        n = find(nodes, "Unlock with fingerprint or face")
        if n and n.bounds[3] < 2100:
            break
        shell("input swipe 500 1500 500 800 400")
        time.sleep(0.8)
    assert n, labels(nodes)
    tap(n)
    for _ in range(3):
        got, nodes = wait([PROMPT], 8)
        if not got:
            break
        shot("switch-prompt")
        finger()
        time.sleep(2)
    nodes = wait("Unlock with fingerprint or face")[1]
    n = find(nodes, "Unlock with fingerprint or face")
    shot("switched-on")
    say("switch shows", n.checked if n else "?", state())
    shell("input keyevent KEYCODE_BACK")


def unlock_by_passphrase() -> None:
    got, nodes = wait("Vault locked", 30)
    f = next(n for n in nodes if n.cls.endswith("EditText"))
    tap(f)
    shell(f"input text {PASS}; input keyevent KEYCODE_ENTER")
    got, nodes = wait("New host", 30)
    assert got, labels(nodes)


# ------------------------------------------------------------------- the runs

results: list[tuple[str, str, dict[str, str], str]] = []


def step(name: str, f) -> None:
    logs(clear=True)
    try:
        r = f()
    except Exception as e:  # noqa: BLE001
        r = f"ERROR {type(e).__name__}: {e}"
        traceback.print_exc()
        shot(re.sub(r"\W+", "-", name) + "-error")
    s, l = state(), logs()
    results.append((name, str(r), s, l))
    say(f"### {name}: {r}\n    {s}")
    if l:
        print("    log: " + l.replace("\n", "\n         "), flush=True)


def install(apk: Path) -> str:
    r = sh("install", "--no-incremental", "-r", str(apk), timeout=300)
    if "Success" not in r:
        raise AssertionError(f"install: {r[-400:]}")
    return "ok, " + " ".join(shell(f"dumpsys package {PKG} | grep -E 'versionName|firstInstallTime|lastUpdateTime'").split())


def kill() -> None:
    shell(f"am force-stop {PKG}")
    time.sleep(1)


def main() -> None:
    set_up_phone()
    say("install old:", install(old_apk))
    make_vault()
    step("turn it on (old build)", switch_on)

    def lock_unlock() -> str:
        lock_now()
        return unlock_now("lock-unlock")
    step("lock and unlock, app not restarted", lock_unlock)

    def restart() -> str:
        kill()
        start()
        return unlock_now("restart")
    step("app restarted, same build", restart)
    step("lock and unlock after the restart", lock_unlock)

    def update() -> str:
        say(install(new_apk))
        start()
        return unlock_now("update")
    step("UPDATE, then open", update)
    step("restart after the update", restart)

    def cancel() -> str:
        kill()
        start()
        got, nodes = wait(PROMPT, 30)
        press("Cancel", exact=True)
        time.sleep(2)
        shot("cancelled")
        nodes = screen()
        first = " | ".join(labels(nodes))[:300] or "(screen keeps moving: spinner?)"
        n = find(nodes, "Use fingerprint or face")
        if n:
            tap(n)
            return f"after Cancel: {first} => again: {unlock_now('cancel-again')}"
        return f"after Cancel: {first}"
    step("prompt cancelled with its button", cancel)

    def back() -> str:
        kill()
        start()
        wait(PROMPT, 30)
        shell("input keyevent KEYCODE_BACK")
        time.sleep(2)
        nodes = screen()
        first = " | ".join(labels(nodes))[:300] or "(screen keeps moving: spinner?)"
        n = find(nodes, "Use fingerprint or face")
        if n:
            tap(n)
            return f"after Back: {first} => again: {unlock_now('back-again')}"
        return f"after Back: {first}"
    step("prompt cancelled with Back", back)

    def wrong() -> str:
        kill()
        start()
        wait(PROMPT, 30)
        finger(7)
        time.sleep(1)
        return unlock_now("wrong-then-right")
    step("wrong finger, then the right one", wrong)

    def screen_locked() -> str:
        # Opened while the phone itself is locked, for instance from a
        # notification or a store that finishes in the background.
        shell("svc power stayon false; input keyevent KEYCODE_SLEEP")
        time.sleep(3)
        kill()
        start()
        time.sleep(6)
        a = state()
        shell("input keyevent KEYCODE_WAKEUP")
        time.sleep(1)
        shell("wm dismiss-keyguard")
        time.sleep(1)
        shell(f"input text {PIN}; input keyevent KEYCODE_ENTER; svc power stayon true")
        time.sleep(3)
        r = unlock_now("phone-locked")
        return f"{r}; while locked: {a}"
    step("app started while the phone is locked", screen_locked)

    def update_open() -> str:
        # Updated while the prompt is showing.
        kill()
        start()
        wait(PROMPT, 30)
        say(install(old_apk), install(new_apk))
        time.sleep(2)
        start()
        return unlock_now("update-over-prompt")
    step("UPDATE while the prompt is showing", update_open)

    def reboot() -> str:
        sh("reboot")
        time.sleep(15)
        sh("wait-for-device")
        for _ in range(90):
            if shell("getprop sys.boot_completed").strip() == "1":
                break
            time.sleep(2)
        sh("root")
        time.sleep(3)
        sh("wait-for-device")
        shell("svc power stayon true; input keyevent KEYCODE_WAKEUP")
        time.sleep(8)
        shell("input keyevent KEYCODE_WAKEUP; wm dismiss-keyguard")
        time.sleep(2)
        shell(f"input text {PIN}; input keyevent KEYCODE_ENTER")
        time.sleep(10)
        start()
        return unlock_now("reboot", seconds=60)
    step("phone restarted", reboot)

    def added() -> str:
        enroll(2)
        kill()
        start()
        r = unlock_now("finger-added")
        return r
    step("another fingerprint added to the phone", added)

    print("\n\n================ SUMMARY")
    for name, r, s, _ in results:
        print(f"- {name}\n    {r}\n    {s}")


if __name__ == "__main__":
    main()
