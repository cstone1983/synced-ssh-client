"""Tests for windows_release.py, against a pretend GitHub. Run: python3 -m unittest discover app/tool"""
import hashlib
import json
import os
import re
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import windows_release as wr

SHA = "a" * 40
OLD = {"windows-v0.1.0": "b" * 40}


class FakeGitHub:
    def __init__(self, releases=(), tags=None, lose_upload=False):
        self.releases = {r["id"]: r for r in releases}
        self.tags = dict(OLD if tags is None else tags)
        self.lose_upload = lose_upload
        self.log = []

    def __call__(self, *args):
        a = list(args)
        assert a.pop(0) == "api"
        method, path, fields = "GET", None, {}
        while a:
            x = a.pop(0)
            if x == "-X":
                method = a.pop(0)
            elif x in ("-f", "-F"):
                k, v = a.pop(0).split("=", 1)
                fields[k] = {"true": True, "false": False}[v] if x == "-F" else v
            elif x == "--input":
                fields["file"] = a.pop(0)
            elif x == "-H":
                a.pop(0)
            else:
                path = x
        if method != "GET":
            self.log.append((method, path.split("?")[0]))
        path, _, query = path.partition("?")
        if "/git/matching-refs/tags/" in path:
            want = path.split("/tags/")[1]
            return json.dumps([{"ref": f"refs/tags/{t}", "object": {"sha": s}} for t, s in self.tags.items() if t.startswith(want)])
        if path.startswith("https://uploads/"):
            r = self.releases[int(path.split("/")[-2])]
            if not self.lose_upload:
                r["assets"].append({"name": query.removeprefix("name="), "size": os.path.getsize(fields["file"]), "state": "uploaded"})
            return "{}"
        if path == "repos/o/r/releases":
            if method == "GET":
                return json.dumps(list(self.releases.values()))
            rid = 100 + len(self.releases)
            assert fields["draft"] is True
            self.releases[rid] = r = {**fields, "id": rid, "assets": [], "author": {"login": wr.BOT},
                                      "upload_url": f"https://uploads/{rid}/assets{{?name,label}}", "html_url": f"https://x/{rid}"}
            return json.dumps(r)
        r = self.releases[int(path.split("/")[-1])]
        if method == "DELETE":
            del self.releases[r["id"]]
            return ""
        if method == "PATCH":
            assert len(r["assets"]) == 2, "published before its files were there"
            r.update(fields)
            self.tags[r["tag_name"]] = r["target_commitish"]
        return json.dumps(r)


def draft(rid, login, tag="windows-v0.3.0"):
    return {"id": rid, "tag_name": tag, "draft": True, "prerelease": False, "assets": [], "author": {"login": login}}


class Decide(unittest.TestCase):
    def test_only_a_higher_version(self):
        tags = {"windows-v0.1.0", "windows-v0.9.0", "windows-v0.10.0", "android-v7.0.0", "windows-v2.0.0-beta1"}
        for version, new in {"0.10.0": False, "0.9.9": False, "0.10.1": True, "0.11.0": True, "1.0.0": True,
                             "1.0.0-beta1": False, "2.0.0": True, "1.0": False}.items():
            self.assertEqual(wr.decide(version, tags)[0], new, version)

    def test_first_ever(self):
        self.assertTrue(wr.decide("0.1.0", set())[0])


class Plan(unittest.TestCase):
    def plan(self, version, ref="refs/heads/main", event="push"):
        with tempfile.TemporaryDirectory() as d:
            out = os.path.join(d, "out")
            env = {"GITHUB_REPOSITORY": "o/r", "GITHUB_REF": ref, "GITHUB_EVENT_NAME": event, "GITHUB_OUTPUT": out}
            with mock.patch.dict(os.environ, env), mock.patch.object(wr, "gh", FakeGitHub()) as g, \
                    mock.patch.object(wr, "pubspec_version", lambda: version), mock.patch.object(wr, "summary"):
                wr.plan()
            self.assertEqual(g.log, [])
            with open(out) as f:
                return f.read()

    def test_main_only(self):
        self.assertEqual(self.plan("0.3.0"), "publish=true\nversion=0.3.0\n")
        self.assertIn("publish=false", self.plan("0.1.0"))
        self.assertIn("publish=false", self.plan("0.3.0", ref="refs/heads/side"))
        self.assertIn("publish=false", self.plan("0.3.0", ref="refs/tags/windows-v0.3.0"))
        self.assertIn("publish=false", self.plan("0.3.0", event="workflow_dispatch"))

    def test_reads_the_real_pubspec(self):
        here = os.path.dirname(os.path.abspath(__file__))
        self.assertRegex(wr.pubspec_version(os.path.join(here, "..", "pubspec.yaml")), r"^\d+\.\d+\.\d+")


class Publish(unittest.TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.dir = d.name
        exe = os.path.join(self.dir, "sshsync-setup-0.3.0.exe")
        with open(exe, "wb") as f:
            f.write(b"installer")
        self.write_sum(hashlib.sha256(b"installer").hexdigest())

    def write_sum(self, digest):
        with open(os.path.join(self.dir, "sshsync-setup-0.3.0.exe.sha256"), "w") as f:
            f.write(f"{digest}  sshsync-setup-0.3.0.exe")

    def publish(self, github, version="0.3.0"):
        env = {"GITHUB_REPOSITORY": "o/r", "GITHUB_SHA": SHA}
        with mock.patch.dict(os.environ, env), mock.patch.object(wr, "gh", github), mock.patch.object(wr, "summary"):
            wr.publish(version, self.dir)

    def test_publishes_with_both_files(self):
        g = FakeGitHub()
        self.publish(g)
        (r,) = g.releases.values()
        self.assertEqual((r["tag_name"], r["draft"], r["prerelease"]), ("windows-v0.3.0", False, False))
        self.assertEqual([a["name"] for a in r["assets"]], ["sshsync-setup-0.3.0.exe", "sshsync-setup-0.3.0.exe.sha256"])
        self.assertEqual(g.tags["windows-v0.3.0"], SHA)

    def test_never_touches_a_version_that_is_out(self):
        g = FakeGitHub(tags={**OLD, "windows-v0.3.0": "c" * 40})
        self.publish(g)
        self.assertEqual(g.log, [])

    def test_wrong_checksum_or_missing_file(self):
        self.write_sum("0" * 64)
        g = FakeGitHub()
        with self.assertRaises(SystemExit):
            self.publish(g)
        with self.assertRaises(SystemExit):
            self.publish(g, "0.4.0")
        self.assertEqual(g.log, [])

    def test_an_upload_that_got_lost_stays_a_draft(self):
        g = FakeGitHub(lose_upload=True)
        with self.assertRaises(SystemExit):
            self.publish(g)
        self.assertTrue(all(r["draft"] for r in g.releases.values()))
        self.assertNotIn("windows-v0.3.0", g.tags)
        # The next run clears that draft and gets it right.
        g.lose_upload = False
        self.publish(g)
        (r,) = g.releases.values()
        self.assertFalse(r["draft"])

    def test_leaves_a_persons_draft_alone(self):
        g = FakeGitHub(releases=[draft(1, "someone")])
        self.publish(g)
        self.assertTrue(g.releases[1]["draft"])
        self.assertEqual(len(g.releases), 2)


class Workflow(unittest.TestCase):
    def test_a_release_waits_for_every_job(self):
        here = os.path.dirname(os.path.abspath(__file__))
        with open(os.path.join(here, "..", "..", ".github", "workflows", "ci.yml"), encoding="utf-8") as f:
            jobs = f.read().split("\njobs:\n")[1]
        names = set(re.findall(r"^  ([\w-]+):$", jobs, re.M))
        needs = re.search(r"^    needs: \[(.*)\]$", jobs.split("\n  windows-release:\n")[1], re.M)[1]
        self.assertEqual(set(needs.split(", ")), names - {"windows-release"})


if __name__ == "__main__":
    unittest.main()
