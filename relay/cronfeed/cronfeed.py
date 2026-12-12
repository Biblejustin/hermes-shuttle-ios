#!/usr/bin/env python3
"""Sends the output of Hermes's scheduled jobs to the push relay, for the app's Updates tab.

Hermes saves every run of a scheduled job as Markdown under <profile home>/cron/output/<job id>/
(`YYYY-MM-DD_HH-MM-SS.md`). Script jobs (no_agent) have no plugin hook and no Inbox, so this reads
those files instead. Run by launchd every minute (relay/cronfeed/pro.scaggs.cronfeed.plist); standard library only.

For each profile with a push_relay.json (the same file the push-relay plugin reads):
  - a run whose output is empty ("**Status:** silent") is skipped;
  - any other run is posted once to the relay's /post, which keeps it 30 days and notifies the
    phones registered for that profile;
  - a run is marked sent only after the relay answers 200, so a sleeping M1 just means a retry
    on the next pass.
The first pass for a profile (no state file yet) posts the last 7 days quietly, without
notifications, and marks anything older as seen.

State: <profile home>/cron_feed_state.json (the file names already sent, per job).

    cronfeed.py            one pass over every profile
    cronfeed.py --dry-run  show what would be sent, send nothing, change no state
"""
from __future__ import annotations

import json
import os
import re
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime
from pathlib import Path

HERMES = Path(os.environ.get("HERMES_ROOT", Path.home() / ".hermes"))
BACKFILL_DAYS = 7
NAME_RE = re.compile(r"^(\d{4}-\d{2}-\d{2})_(\d{2})-(\d{2})-(\d{2})\.md$")
MAX_TEXT = 48 * 1024
BACKFILL = "__backfill__"  # state key: still in the quiet first pass


def profile_homes():
    """(profile name, home) for the default profile and every named one with relay settings."""
    homes = [("default", HERMES)]
    profiles = HERMES / "profiles"
    if profiles.is_dir():
        homes += [(p.name, p) for p in sorted(profiles.iterdir()) if p.is_dir()]
    return [(name, home) for name, home in homes if (home / "push_relay.json").exists()]


def parse(path: Path):
    """(title, body) of one saved run, or None when the run had nothing to say.

    Hermes writes three shapes (cron/scheduler.py, _job_doc_header):
      header, "---", output                      a run with output
      header, "**Status:** silent|no_change ..."  nothing to say: skipped
      header, "**Status:** script failed", error  a failure, shown with "(failed)" in the title
    and "# Cron Job: <id> (FAILED)" followed by the error when the run never started.
    """
    text = path.read_text(encoding="utf-8", errors="replace")
    head, sep, body = text.partition("\n---\n")
    status = re.search(r"^\*\*Status:\*\*\s*(.*)$", head, re.M)
    if status and re.match(r"(silent|no_change)", status.group(1), re.I):
        return None
    if not sep:
        # No separator: the text after the status line (or after the title) is the error.
        cut = status.end() if status else (text.find("\n") + 1 if text.startswith("# ") else 0)
        head, body = text[:cut], text[cut:]
    body = body.strip()
    if not body:
        return None
    m = re.search(r"^# Cron Job:\s*(.+)$", head, re.M)
    title = m.group(1).strip() if m else path.parent.name
    failed = (status and re.search(r"fail|blocked|error", status.group(1), re.I)) or title.endswith("(FAILED)")
    title = re.sub(r"\s*\(FAILED\)$", "", title)
    return (f"{title} (failed)" if failed else title), body[:MAX_TEXT]


def ran_at(path: Path) -> float:
    m = NAME_RE.match(path.name)
    if not m:
        return path.stat().st_mtime
    day, hh, mm, ss = m.groups()
    return datetime.strptime(f"{day} {hh}:{mm}:{ss}", "%Y-%m-%d %H:%M:%S").timestamp()  # local time


def post(cfg: dict, item: dict) -> bool:
    req = urllib.request.Request(
        cfg["url"].rstrip("/") + "/post", data=json.dumps(item).encode(), method="POST",
        headers={"Authorization": f"Bearer {cfg['key']}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            return resp.status == 200
    except urllib.error.HTTPError as exc:
        print(f"relay refused {item['id']}: HTTP {exc.code}", file=sys.stderr)
        return False
    except OSError as exc:  # M1 asleep or off the tailnet: try again next pass
        print(f"relay unreachable: {exc}", file=sys.stderr)
        return False


def run_profile(name: str, home: Path, dry_run: bool) -> None:
    cfg = json.loads((home / "push_relay.json").read_text())
    if not (cfg.get("url") and cfg.get("key")):
        return
    output = home / "cron" / "output"
    if not output.is_dir():
        return
    state_path = home / "cron_feed_state.json"
    state = json.loads(state_path.read_text()) if state_path.exists() else {BACKFILL: True}
    # Quiet until one pass gets every backfill item to the relay, so a relay that was asleep on the
    # first pass doesn't turn last week's runs into notifications later.
    first = bool(state.get(BACKFILL))
    now = time.time()
    changed = not state_path.exists()
    failures = 0
    for job_dir in sorted(p for p in output.iterdir() if p.is_dir()):
        sent = set(state.get(job_dir.name, []))
        for path in sorted(job_dir.glob("*.md")):
            if path.name in sent:
                continue
            when = ran_at(path)
            parsed = parse(path)
            old = now - when > BACKFILL_DAYS * 86400
            if parsed is None or (first and old):
                sent.add(path.name)  # nothing to show, or too old to backfill
                changed = True
                continue
            title, body = parsed
            item = {"id": f"{job_dir.name}/{path.stem}", "job": job_dir.name, "title": title,
                    "body": body, "ran_at": when, "quiet": first}
            if dry_run:
                print(f"[{name}] would post {item['id']} {title!r} ({len(body)} chars){' quiet' if first else ''}")
                continue
            if post(cfg, item):
                print(f"[{name}] posted {item['id']} {title!r}{' (quiet backfill)' if first else ''}")
                sent.add(path.name)
                changed = True
            else:
                failures += 1
        # Keep the list bounded: names only matter while their files still exist.
        existing = {p.name for p in job_dir.glob("*.md")}
        state[job_dir.name] = sorted(sent & existing)
    if first and not failures and not dry_run:
        state.pop(BACKFILL, None)
        changed = True
    if changed and not dry_run:
        tmp = state_path.with_suffix(".tmp")
        tmp.write_text(json.dumps(state, indent=1))
        os.chmod(tmp, 0o600)
        tmp.replace(state_path)


def main() -> None:
    dry_run = "--dry-run" in sys.argv
    for name, home in profile_homes():
        try:
            run_profile(name, home, dry_run)
        except Exception as exc:  # one bad profile must not stop the others
            print(f"[{name}] error: {exc}", file=sys.stderr)


if __name__ == "__main__":
    main()
