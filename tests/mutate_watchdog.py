#!/usr/bin/env python3
"""
Proof that tests/test_watchdog.py can fail.

A test suite that has only ever been seen passing is not evidence of anything.
This script copies the scripts + tests into a scratch directory, breaks one
thing at a time, and asserts that the suite goes red for every single break.
If any mutation survives, that line of the watchdog is effectively untested and
the script exits non-zero.

Run:  python tests/mutate_watchdog.py
"""
from __future__ import annotations

import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent

# (name, what it breaks, old text, new text)
MUTATIONS = [
    # --- 17 พ.ย. · ด่านใหม่สามตัว ---
    (
        "M12 weekly brief staleness",
        "a week could pass with no published brief and nothing would say so",
        "    if published < due:",
        "    if published < due - timedelta(days=99):",
    ),
    (
        "M13 saturday grace removed",
        "the brief gate would fire every Saturday morning before the queue "
        "has even dispatched the run, and a gate that cries wolf stops being read",
        "    if today.weekday() == 5:\n        return []",
        "    if False:\n        return []",
    ),
    (
        "M14 membership snapshot staleness",
        "pg_cron could stop taking snapshots and we would find out on the day "
        "we open the history and see the gap -- the day it cannot be bought back",
        "    if age >= MAX_SNAPSHOT_AGE_DAYS:",
        "    if age >= MAX_SNAPSHOT_AGE_DAYS + 30:",
    ),
    (
        "M15 fetch pulse threshold",
        "the daily job could stop running for days while the five-day rule "
        "still reports everything as normal over a long weekend",
        "    if gap >= MAX_FETCH_GAP_HOURS:",
        "    if gap >= MAX_FETCH_GAP_HOURS * 10:",
    ),
    (
        "M16 pulse gate unplugged from build_findings",
        "the gate would still pass its own tests while never running in production",
        "    findings += check_fetch_pulse(snapshot.fetch_last_at, now)",
        "    findings += []",
    ),
    (
        "M1 no-data threshold",
        "price data could stop arriving for 99 days without a word",
        "MAX_DATA_AGE_DAYS = 5",
        "MAX_DATA_AGE_DAYS = 99",
    ),
    (
        "M2 integrity staleness",
        "the nightly integrity job could stop and never be noticed",
        "MAX_INTEGRITY_AGE_DAYS = 2",
        "MAX_INTEGRITY_AGE_DAYS = 99",
    ),
    (
        "M3 classification grace",
        "a missing quarter would never be reported",
        "CLASSIFICATION_GRACE_DAYS = 8",
        "CLASSIFICATION_GRACE_DAYS = 999",
    ),
    (
        "M4 FOMC early warning",
        "the calendar would only be mentioned once it is nearly empty",
        "FOMC_NOTE_DAYS = 183",
        "FOMC_NOTE_DAYS = 62",
    ),
    (
        "M5 fact sheet comparison",
        "a missing fact sheet would pass unnoticed",
        "    if facts_max < as_of:",
        "    if False and facts_max < as_of:",
    ),
    (
        "M6 integrity verdict inverted",
        "green checks reported as failures and failures as green",
        'bad = [r for r in latest_rows if r.get("status") != "ok"]',
        'bad = [r for r in latest_rows if r.get("status") == "ok"]',
    ),
    (
        "M7 flagged severity",
        "a flagged price would read as a breakage",
        '            NOTE,\n            "flagged",',
        '            ALERT,\n            "flagged",',
    ),
    (
        "M9 completeness check disabled",
        "a sheet built from a partial universe would pass unmentioned",
        '    if coverage.get("is_complete"):\n        return []',
        "    if True:\n        return []",
    ),
    (
        "M10 duplicate-alert suppression inverted",
        "one bad morning would send two alerts about the same cause",
        "    findings += coverage\n    if not coverage:",
        "    findings += coverage\n    if True:",
    ),
    (
        "M11 heartbeat drops the count",
        "a universe shrinking week by week would never be seen",
        '    return f"ราคา {coverage[\'n_priced\']}/{baseline}"',
        '    return "ราคา —"',
    ),
    (
        "M8 integrity reads every run",
        "a failure fixed days ago would keep alerting forever",
        '    latest_rows = [r for r, d in zip(rows, days) if d == latest]\n'
        '    bad = [r for r in latest_rows if r.get("status") != "ok"]',
        "    latest_rows = list(rows)\n"
        '    bad = [r for r in latest_rows if r.get("status") != "ok"]',
    ),
    # --- 25 ธ.ค. · รอบ 1b: ด่าน proconfig + บรรทัดสรุปท่อข้อมูล ---
    (
        "M17 lost settings never alert",
        "create or replace could wipe statement_timeout and the fact-sheet "
        "job would die the next day with nothing saying why (rule 7.4.1)",
        "        if lost:\n",
        "        if False:\n",
    ),
    (
        "M18 unreadable settings are silent",
        "the day the code ships before the .sql file is run, or the RPC "
        "loses its grant, the gate would quietly stop checking anything",
        '    if rows is None:\n        return [Finding(\n            ALERT, "fn_settings_unreadable",',
        '    if rows is None:\n        return []\n        return [Finding(\n            ALERT, "fn_settings_unreadable",',
    ),
    (
        "M19 a vanished function is ignored",
        "a renamed or dropped fact-sheet function would read as healthy",
        '            findings.append(Finding(ALERT, "fn_missing", f"ไม่พบฟังก์ชัน {fn} ในฐานข้อมูล"))\n',
        "",
    ),
    (
        "M20 timeout dropped from the required list",
        "the one setting that actually matters would stop being watched",
        '    "build_daily_facts(date,boolean)": ("search_path=public, pg_temp", "statement_timeout=60s"),',
        '    "build_daily_facts(date,boolean)": ("search_path=public, pg_temp",),',
    ),
    (
        "M21 settings gate not wired in",
        "the gate exists and is tested but never runs",
        "    findings += check_function_settings(snapshot.function_settings)\n",
        "",
    ),
    (
        "M22 an RPC error reads as an empty answer",
        "a permission error would turn into 'both functions missing' "
        "instead of 'could not read', sending the reader after the wrong cause",
        '        print(f"function_settings unreadable: {exc}", file=sys.stderr)\n        return None',
        '        print(f"function_settings unreadable: {exc}", file=sys.stderr)\n        return []',
    ),
    (
        "M23 heartbeat loses the pipeline numbers",
        "the three newer gates go back to speaking only when they fire, "
        "so a slow drift is never seen (8.27.6)",
        '            f"{integrity_summary(snapshot.integrity)} · flagged {len(snapshot.flagged)} · "\n'
        '            f"{pipeline_summary(snapshot, now)}"',
        '            f"{integrity_summary(snapshot.integrity)} · flagged {len(snapshot.flagged)}"',
    ),
    (
        "M24 heartbeat counts presence not settings",
        "the daily line would say timeout 2/2 on the morning the timeout is gone",
        "                 if fn in have and set(needed) <= have[fn])",
        "                 if fn in have)",
    ),
    # --- 25 ธ.ค. · รอบ N1 · ตาข่ายจับแผ่น fact ที่ผิด ---
    (
        "M25 facts_drift threshold 1",
        "IEF on its ex-dividend day would page every month-start for a sheet that is fine",
        "FACTS_DRIFT_MIN_TICKERS = 3",
        "FACTS_DRIFT_MIN_TICKERS = 1",
    ),
    (
        "M26 facts_drift threshold 99",
        "a sheet with 74 of 93 funds wrong (11 Dec 2026) would pass in silence",
        "FACTS_DRIFT_MIN_TICKERS = 3",
        "FACTS_DRIFT_MIN_TICKERS = 99",
    ),
    (
        "M27 facts_drift unreadable is silent",
        "a missing RPC would look exactly like a clean morning",
        "    if rows is None:\n        return [Finding(\n            ALERT, \"facts_drift_unreadable\",",
        "    if rows is None:\n        return []\n        return [Finding(\n            ALERT, \"facts_drift_unreadable\",",
    ),
    (
        "M28 facts_drift not wired",
        "the check would exist and never run",
        "    findings += check_facts_drift(snapshot.facts_drift)\n",
        "",
    ),
    (
        "M29 facts_drift reads too few sheets",
        "the RPC would be asked for a different window than the one this file documents",
        "FACTS_DRIFT_SHEETS = 5",
        "FACTS_DRIFT_SHEETS = 1",
    ),
    (
        "M30 facts_drift tolerance loosened",
        "a 1-point error in a published brief would no longer count as drift",
        "FACTS_DRIFT_TOL_PP = 0.05",
        "FACTS_DRIFT_TOL_PP = 5.0",
    ),
    (
        "M31 reader swallows into empty list",
        "an RPC error would read as five clean sheets instead of an alert",
        "        print(f\"facts_drift unreadable: {exc}\", file=sys.stderr)\n        return None",
        "        print(f\"facts_drift unreadable: {exc}\", file=sys.stderr)\n        return []",
    ),
    (
        "M32 heartbeat hides drifted sheets",
        "the daily line would say 5/5 on a morning with a bad sheet",
        "        sheets = f\"แผ่นตรงราคา {n - len(drifted_sheets(snapshot.facts_drift))}/{n}\"",
        "        sheets = f\"แผ่นตรงราคา {n}/{n}\"",
    ),
]


def run_suite(root: Path) -> bool:
    """True when the suite passes."""
    # -B for the same reason as tests/mutate_brief.py: a cached .pyc from the
    # previous mutation's run can make this script report "caught" for a
    # mutation the suite never catches.
    result = subprocess.run(
        [sys.executable, "-B", "-m", "pytest", "tests/test_watchdog.py", "-q"],
        cwd=root,
        capture_output=True,
        text=True,
    )
    return result.returncode == 0


def main() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp) / "repo"
        base.mkdir()
        for folder in ("scripts", "tests"):
            shutil.copytree(REPO / folder, base / folder)

        print("baseline (nothing broken):", end=" ")
        if not run_suite(base):
            print("FAILED -- the suite is red before any mutation")
            return 1
        print("passes")

        target = base / "scripts" / "watchdog.py"
        original = target.read_text(encoding="utf-8")

        survivors = []
        for name, breaks, old, new in MUTATIONS:
            if original.count(old) != 1:
                print(f"{name:32s} SKIPPED -- anchor text found {original.count(old)}x")
                survivors.append(name)
                continue
            target.write_text(original.replace(old, new), encoding="utf-8")
            passed = run_suite(base)
            target.write_text(original, encoding="utf-8")
            status = "SURVIVED" if passed else "caught"
            print(f"{name:32s} {status:9s} ({breaks})")
            if passed:
                survivors.append(name)

        print()
        if survivors:
            print(f"{len(survivors)} mutation(s) survived: {', '.join(survivors)}")
            return 1
        print(f"all {len(MUTATIONS)} mutations caught -- the suite can go red")
        return 0


if __name__ == "__main__":
    sys.exit(main())
