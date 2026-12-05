"""Tests for check_permissions.py. Run: python3 -m unittest discover app/tool"""
import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, "check_permissions.py")
ALLOW = os.path.join(HERE, "..", "android", "permissions-allowlist.txt")

MANIFEST = """<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="dev.sshsync.sshsync">
  <uses-permission android:name="android.permission.INTERNET"/>
  <uses-permission android:name="com.android.vending.BILLING"/>
  <permission android:name="dev.sshsync.sshsync.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION" android:protectionLevel="signature"/>
  <uses-permission android:name="dev.sshsync.sshsync.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION"/>
  <application>
    <service android:name="androidx.work.impl.background.systemjob.SystemJobService" android:permission="android.permission.BIND_JOB_SERVICE"/>
    <receiver android:name="androidx.profileinstaller.ProfileInstallReceiver" android:permission="android.permission.DUMP"/>
    <service android:name="com.google.android.gms.auth.api.signin.RevocationBoundService" android:permission="com.google.android.gms.auth.api.signin.permission.REVOCATION_NOTIFICATION"/>
  </application>
</manifest>
"""

AAPT = """package: dev.sshsync.sshsync.dev
uses-permission: name='android.permission.INTERNET'
uses-permission: name='com.android.vending.BILLING'
permission: dev.sshsync.sshsync.dev.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION
"""


def run(text):
    return subprocess.run([sys.executable, TOOL, ALLOW], input=text, text=True, capture_output=True)


class CheckPermissions(unittest.TestCase):
    def test_manifest_component_guards_are_not_held_permissions(self):
        r = run(MANIFEST)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertNotIn("BIND_JOB_SERVICE", r.stdout)
        self.assertNotIn("DUMP", r.stdout)
        self.assertIn("com.android.vending.BILLING", r.stdout)

    def test_manifest_with_a_new_permission_fails(self):
        r = run(MANIFEST.replace("<application>",
            '<uses-permission android:name="android.permission.READ_CONTACTS"/><application>'))
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("NOT ALLOWED  android.permission.READ_CONTACTS", r.stdout)

    def test_aapt_output(self):
        r = run(AAPT)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("com.android.vending.BILLING", r.stdout)
        self.assertNotEqual(run(AAPT + "uses-permission: name='android.permission.RECORD_AUDIO'\n").returncode, 0)

    def test_empty_input_fails(self):
        self.assertNotEqual(run("").returncode, 0)


if __name__ == "__main__":
    unittest.main()
