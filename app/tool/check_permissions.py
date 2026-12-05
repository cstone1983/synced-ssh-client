#!/usr/bin/env python3
"""Fail if a built app asks for a permission that is not in the allowlist.

Usage: check_permissions.py ALLOWLIST < input

The input is either `aapt2 dump permissions app.apk` (CI's APK) or the XML
from `bundletool dump manifest` (the Play bundle). From the XML only the
permissions the app asks for (<uses-permission>, <uses-permission-sdk-23>)
or declares (<permission>) count. An android:permission attribute on a
service or receiver is not one of them: it is a guard that other apps need
to call that component (for example BIND_JOB_SERVICE on a JobService, so
only the system can start it), and the app does not hold it.
"""
import fnmatch
import re
import sys
import xml.etree.ElementTree as ET

ANDROID = "{http://schemas.android.com/apk/res/android}"
TAGS = {"uses-permission", "uses-permission-sdk-23", "permission"}


def names(text):
    if text.lstrip().startswith("<"):
        root = ET.fromstring(text)
        return {e.get(ANDROID + "name") for e in root.iter() if e.tag in TAGS} - {None}
    return set(re.findall(
        r"[A-Za-z0-9_.]+\.permission\.[A-Za-z0-9_]+"
        r"|[A-Za-z0-9_.]+\.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION"
        r"|com\.android\.vending\.BILLING", text))


def main():
    allow = [l.strip() for l in open(sys.argv[1]) if l.strip() and not l.startswith("#")]
    found = sorted(names(sys.stdin.read()))
    if not found:
        sys.exit("No permissions found in the input; the dump step probably failed.")
    bad = [p for p in found if not any(fnmatch.fnmatch(p, a) for a in allow)]
    print("Permissions in the build:")
    for p in found:
        print(("  NOT ALLOWED  " if p in bad else "  ok           ") + p)
    if bad:
        sys.exit("Add a reason to store/permissions.md and the allowlist, or remove the permission.")


if __name__ == "__main__":
    main()
