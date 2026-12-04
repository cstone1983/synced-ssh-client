#!/usr/bin/env python3
"""Fail if a built app asks for a permission that is not in the allowlist.

Usage: check_permissions.py ALLOWLIST < permission names, one per line
(from `aapt2 dump permissions app.apk` or `bundletool dump manifest`; any
line format works, permission names are picked out of it).
"""
import fnmatch
import re
import sys

allow = [l.strip() for l in open(sys.argv[1]) if l.strip() and not l.startswith("#")]
found = sorted(set(re.findall(r"[A-Za-z0-9_.]+\.permission\.[A-Za-z0-9_]+|[A-Za-z0-9_.]+\.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION", sys.stdin.read())))
if not found:
    sys.exit("No permissions found in the input; the dump step probably failed.")
bad = [p for p in found if not any(fnmatch.fnmatch(p, a) for a in allow)]
print("Permissions in the build:")
for p in found:
    print(("  NOT ALLOWED  " if p in bad else "  ok           ") + p)
if bad:
    sys.exit("Add a reason to store/permissions.md and the allowlist, or remove the permission.")
