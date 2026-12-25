#!/usr/bin/env python3
"""Publishes the Windows app when a merge to main raises its version.

  windows_release.py plan               is pubspec's version new? (read only)
  windows_release.py publish VER DIR    publish DIR's installer as windows-vVER

Both run in ci.yml. `plan` needs only read access; `publish` runs in the one
job that may write. See docs/RELEASING.md.
"""
import hashlib
import json
import os
import re
import subprocess
import sys

PREFIX = "windows-v"
BOT = "github-actions[bot]"
PLAIN = re.compile(r"\d+\.\d+\.\d+")


def gh(*args):
    r = subprocess.run(["gh", *args], capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit(f"gh {' '.join(args[:3])} failed: {r.stderr.strip()}")
    return r.stdout


def gh_list(path):
    """Every page of a GitHub list."""
    out, page = [], 1
    while True:
        items = json.loads(gh("api", f"{path}{'&' if '?' in path else '?'}per_page=100&page={page}"))
        out += items
        if len(items) < 100:
            return out
        page += 1


def summary(text):
    print(text)
    if path := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(path, "a", encoding="utf-8") as f:
            f.write(text + "\n")


def pubspec_version(path="app/pubspec.yaml"):
    with open(path, encoding="utf-8") as f:
        m = re.search(r"^version:\s*([^+\s]+)", f.read(), re.M)
    if not m:
        raise SystemExit(f"no version in {path}")
    return m[1]


def number(version):
    return tuple(int(p) for p in version.split("."))


def decide(version, tags):
    """(whether to publish, why), given the windows-v tags already there."""
    if not PLAIN.fullmatch(version):
        return False, f"{version} is a test version, and only plain ones like 1.2.3 are published by themselves"
    out = [t[len(PREFIX):] for t in tags if t.startswith(PREFIX) and PLAIN.fullmatch(t[len(PREFIX):])]
    newest = max(out, key=number, default=None)
    if newest and number(version) <= number(newest):
        return False, f"{version} is not higher than {newest}, which is already out"
    return True, f"{version} is higher than {newest or 'nothing'}, the newest one out"


def tags(repo):
    # Published releases too: a release always has its tag, but be sure.
    refs = [r["ref"].removeprefix("refs/tags/") for r in gh_list(f"repos/{repo}/git/matching-refs/tags/{PREFIX}")]
    rel = [r["tag_name"] for r in gh_list(f"repos/{repo}/releases") if not r["draft"]]
    return set(refs) | set(rel)


def plan():
    version = pubspec_version()
    new, why = decide(version, tags(os.environ["GITHUB_REPOSITORY"]))
    main = os.environ["GITHUB_REF"] == "refs/heads/main" and os.environ["GITHUB_EVENT_NAME"] == "push"
    if new and main:
        summary(f"Windows release: {version} is published once every check here passes. {why}.")
    elif new:
        summary(f"Windows release: merging this to main publishes {version}. {why}.")
    else:
        summary(f"Windows release: none. {why}.")
    if path := os.environ.get("GITHUB_OUTPUT"):
        with open(path, "a", encoding="utf-8") as f:
            f.write(f"publish={'true' if new and main else 'false'}\nversion={version}\n")


def files(version, folder):
    """The installer and its checksum file, checked against each other."""
    name = f"sshsync-setup-{version}.exe"
    exe, summed = os.path.join(folder, name), os.path.join(folder, name + ".sha256")
    for f in (exe, summed):
        if not os.path.isfile(f):
            raise SystemExit(f"{f} is missing; the folder has {sorted(os.listdir(folder))}")
    with open(exe, "rb") as f:
        digest = hashlib.sha256(f.read()).hexdigest()
    with open(summed, encoding="ascii") as f:
        if f.read().split()[0].lower() != digest:
            raise SystemExit("the installer does not match its .sha256")
    return exe, summed, digest


def publish(version, folder):
    repo, sha = os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_SHA"]
    tag = PREFIX + version
    exe, summed, digest = files(version, folder)
    new, why = decide(version, tags(repo))
    if not new:
        summary(f"Nothing published: {why}.")
        return
    for r in gh_list(f"repos/{repo}/releases"):
        if r["draft"] and r["tag_name"] == tag:
            if r["author"]["login"] == BOT:
                # Left by a run that stopped halfway; nobody ever saw it.
                gh("api", "-X", "DELETE", f"repos/{repo}/releases/{r['id']}")
            else:
                summary(f"Note: {r['author']['login']} has an unpublished draft for {tag}. It was left alone.")

    # A draft first, so the app never finds a release without its files.
    made = json.loads(gh(
        "api", "-X", "POST", f"repos/{repo}/releases",
        "-f", f"tag_name={tag}", "-f", f"target_commitish={sha}",
        "-f", f"name=SSH Sync for Windows {version}",
        "-f", "body=" + (
            f"Download {os.path.basename(exe)} to install SSH Sync. If you already have it, the app offers "
            "this update by itself, or go to Settings > Check for updates.\n\n"
            "The installer is not code-signed, so Windows warns when you run it by hand.\n\n"
            f"Built from {sha}. SHA-256: {digest}"),
        "-F", "draft=true", "-F", "prerelease=false"))
    rid = made["id"]
    upload = made["upload_url"].split("{")[0]
    want = {}
    for f in (exe, summed):
        name = os.path.basename(f)
        want[name] = os.path.getsize(f)
        gh("api", "-X", "POST", f"{upload}?name={name}", "-H", "Content-Type: application/octet-stream", "--input", f)
    got = json.loads(gh("api", f"repos/{repo}/releases/{rid}"))["assets"]
    if {a["name"]: a["size"] for a in got if a["state"] == "uploaded"} != want:
        raise SystemExit("the draft's files are not what was uploaded, so it stays a draft")

    # Sends the tag's commit again: publishing is what makes the tag.
    done = json.loads(gh(
        "api", "-X", "PATCH", f"repos/{repo}/releases/{rid}",
        "-f", f"tag_name={tag}", "-f", f"target_commitish={sha}", "-F", "draft=false", "-F", "prerelease=false"))
    ref = [r for r in gh_list(f"repos/{repo}/git/matching-refs/tags/{tag}") if r["ref"] == f"refs/tags/{tag}"]
    if done["draft"] or done["prerelease"] or not ref or ref[0]["object"]["sha"] != sha:
        raise SystemExit(f"{tag} is out, but not as expected: look at {done['html_url']}")
    summary(f"Published {tag} from {sha}: {done['html_url']}")


if __name__ == "__main__":
    if sys.argv[1:] == ["plan"]:
        plan()
    elif len(sys.argv) == 4 and sys.argv[1] == "publish":
        publish(sys.argv[2], sys.argv[3])
    else:
        raise SystemExit(__doc__)
