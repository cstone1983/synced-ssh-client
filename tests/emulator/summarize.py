#!/usr/bin/env python3
"""Turns the step reports the test uploaded into the job summary.

Fails (exit 1) when a step failed that is not listed in known_issues.json,
when a suite left no report, or when a suite's test process crashed before
its last step. Known issues and skipped steps are listed, never hidden.
"""

from __future__ import annotations

import json
import os
import sys
from pathlib import Path

here = Path(__file__).resolve().parent
out = Path(sys.argv[1]) if len(sys.argv) > 1 else here / "out"
reports = out / "reports"
known = json.loads((here / "known_issues.json").read_text()).get("issues", {})
SUITES = {"main": "Deep dive (sideloaded build)", "vpn": "Home VPN (sideloaded build)", "pro": "Pro gating (Play build)"}
if chosen := os.environ.get("SUITES", "").split():
    SUITES = {k: v for k, v in SUITES.items() if k in chosen}

lines: list[str] = ["# Android emulator deep dive", ""]
problems: list[str] = []
known_hit: list[str] = []

for suite, title in SUITES.items():
    p = reports / suite / "report.json"
    if not p.exists():
        problems.append(f"{title}: no report (the app never started or the test crashed at once)")
        lines += [f"## {title}", "", "No report. See the test log artifact.", ""]
        continue
    r = json.loads(p.read_text())
    steps = r.get("steps", [])
    count = {s: sum(1 for x in steps if x["status"] == s) for s in ("pass", "fail", "skip", "running")}
    lines += [f"## {title}", "",
              f"{count['pass']} passed, {count['fail']} failed, {count['skip']} skipped, {len(steps)} steps.", ""]
    if count["running"]:
        problems.append(f"{title}: the test stopped during \"{next(x['name'] for x in steps if x['status'] == 'running')}\"")
    exit_file = out / f"{suite}-exit"
    rc = exit_file.read_text().strip() if exit_file.exists() else ""
    # Exit 1 with a finished report means a failed step or an app error the
    # report already lists; anything else (124 = timed out) is its own problem.
    if rc not in ("0", "") and not (rc == "1" and not count["running"]):
        problems.append(f"{title}: the test process exited with {rc}")
    fails = [x for x in steps if x["status"] == "fail"]
    if fails:
        lines += ["| Area | Step | What happened |", "|---|---|---|"]
        for x in fails:
            key = f"{suite}:{x['name']}"
            first = (x.get("error") or "").split("\n")[0].replace("|", "\\|")[:300]
            tag = ""
            if key in known:
                tag = f" **(known: {known[key]})**"
                known_hit.append(key)
            else:
                problems.append(f"{title}: {x['name']}")
            lines.append(f"| {x['area']} | {x['name']}{tag} | {first} |")
        lines.append("")
    skips = [x for x in steps if x["status"] == "skip"]
    if skips:
        lines += ["<details><summary>Skipped steps</summary>", ""]
        lines += [f"- {x['area']}: {x['name']} ({x.get('error', '')})" for x in skips]
        lines += ["", "</details>", ""]
    if r.get("ui_errors"):
        lines += ["**UI errors seen** (layout overflows, exceptions while drawing):", ""]
        new_ui = []
        for e in dict.fromkeys(r["ui_errors"]):
            # Known UI errors are listed by message, whichever step saw them.
            key = next((k for k in known if k.startswith(f"{suite}:ui:") and e.endswith(k[len(f"{suite}:ui:"):])), None)
            if key:
                known_hit.append(key)
                lines.append(f"- {e} **(known: {known[key]})**")
            else:
                new_ui.append(e)
                lines.append(f"- {e}")
        lines.append("")
        if new_ui:
            problems.append(f"{title}: {len(new_ui)} new UI error(s)")
    if r.get("notes"):
        lines += ["<details><summary>Notes and timings</summary>", ""]
        lines += [f"- {n}" for n in r["notes"]]
        lines += ["", "</details>", ""]

stale = sorted(set(known) - set(known_hit))
if stale:
    lines += ["Known issues that did not show up this time (fixed? remove them from known_issues.json):", ""]
    lines += [f"- {k}" for k in stale]
    lines.append("")

lines += ["Screenshots: the **emulator-reports** artifact, one folder per suite.", ""]
verdict = "PASS" if not problems else "FAIL"
lines.insert(2, f"**{verdict}**" + ("" if not problems else ": " + "; ".join(problems)))
lines.insert(3, "")

text = "\n".join(lines)
(out / "summary.md").write_text(text)
if os.environ.get("GITHUB_STEP_SUMMARY"):
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as f:
        f.write(text + "\n")
print(text)
sys.exit(0 if not problems else 1)
