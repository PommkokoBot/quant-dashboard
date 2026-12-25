#!/usr/bin/env python3
"""
Daily watchdog for Quant-Dashboard: asks the database what its state is and
reports to Telegram.

Why a separate job instead of a notification inside each existing workflow:
the failure we most need to catch is "the job never ran at all", and a
notification that lives inside that job cannot fire in exactly that case. This
one asks about *state* (is there a fact sheet for the latest trading day? were
yesterday's integrity checks green?) rather than reporting on its own run, so
an absence is visible.

It sends a short line every day even when everything is fine. That is on
purpose: a notifier that is silent when healthy is indistinguishable from a
notifier that is dead, so silence has to mean something.

Read-only. This script never writes to the database, and it deliberately
contains no trading-calendar logic of its own -- "what is the latest data date"
comes from data_as_of(), "which instruments are stale" from
data_health_report(), and "did all of the day's prices arrive" from
coverage_report(), so there is no second implementation to drift
(tool-quant-dashboard.md rule 7.2).

Env vars required:
  SUPABASE_URL
  SUPABASE_SERVICE_ROLE_KEY
  TELEGRAM_BOT_TOKEN
  TELEGRAM_CHAT_ID

Usage:
  python scripts/watchdog.py              # check and send
  python scripts/watchdog.py --dry-run    # check and print, send nothing
"""
from __future__ import annotations

import argparse
import os
import sys
from dataclasses import dataclass, field
from datetime import date, datetime, timedelta, timezone

# ---------------------------------------------------------------------------
# Thresholds. Every one of these is a judgement call, so they live together
# here rather than being buried in the functions that use them.
# ---------------------------------------------------------------------------

# No new price rows at all for this many CALENDAR days is wrong under every
# holiday schedule: the longest run of consecutive non-trading days in the US
# is 4 (Fri holiday + weekend + Mon holiday has never happened, but Thu-Fri-Sat-Sun
# has). 5 is the first value that cannot produce a false alarm.
MAX_DATA_AGE_DAYS = 5

# integrity_log is written by pg_cron at 01:00 UTC daily. Two days without a
# row means the job itself stopped.
MAX_INTEGRITY_AGE_DAYS = 2

# รูปสมาชิกถ่ายทุกวัน 01:20 UTC และ watchdog เดิน 09:00 UTC ดังนั้นวันปกติ
# รูปล่าสุดต้องเป็นของวันนี้ (อายุ 0) · ตั้ง 2 เพื่อให้สะดุดหนึ่งคืนไม่ดัง
MAX_SNAPSHOT_AGE_DAYS = 2

# ท่อข้อมูลรายวัน · วัดเป็นชั่วโมง ไม่ใช่วัน
# เวลาที่ตั้ง cron คือ 04:00 UTC แต่คิวของ GitHub ส่งงานช้าเสมอ วัดจริงได้
# 1.9 ถึง 10.5 ชม. (คอมเมนต์ใน daily-fetch.yml) และสามวัน 14-16 พ.ย. 2026
# เริ่มจริง 11:09 / 11:43 / 12:22 UTC คือช้า 7.2-8.4 ชม.
# ด่านนี้เดินวันละครั้ง จึงต้องทนได้หนึ่งรอบเต็มบวกเวลาที่คิวช้าที่สุด
# มิฉะนั้นมันจะดังทุกเช้าเพราะรอบของวันนั้นยังไม่ถึงคิว
FETCH_CYCLE_HOURS = 24
FETCH_QUEUE_GRACE_HOURS = 12
MAX_FETCH_GAP_HOURS = FETCH_CYCLE_HOURS + FETCH_QUEUE_GRACE_HOURS

# quarterly-classification runs on days 1-5 of Jan/Apr/Jul/Oct. Give it a few
# days of slack before calling a missing quarter a problem.
CLASSIFICATION_GRACE_DAYS = 8

# Report a freshly computed quarter once, not every day for three months.
CLASSIFICATION_NEWS_DAYS = 7

# The FOMC calendar is curated by hand and has to be extended once a year.
FOMC_NOTE_DAYS = 183
FOMC_ALERT_DAYS = 61

# ค่าที่ต้องติดอยู่กับฟังก์ชันในฐานข้อมูล (proconfig) · กติกา §7.4.1
# `create or replace function` ล้างค่าพวกนี้ทิ้งเงียบ ๆ ไม่มี error · ถ้า
# statement_timeout หาย งานสร้างแผ่น fact จะตายด้วยเพดาน 8 วินาทีของ PostgREST
# ในวันรุ่งขึ้น ไม่ใช่ตอน deploy · ด่านนี้อ่านผ่าน RPC function_settings()
# (sql/2026-12-25_watchdog_1b.sql) เพราะ PostgREST มองไม่เห็น pg_catalog
# คีย์คือลายเซ็นแบบ regprocedure ตามที่ function_settings() คืน — ไม่มีช่องว่าง
# หลังจุลภาค · Peat เคาะ 25 ธ.ค. ให้เฝ้าแค่สองฟังก์ชันนี้
REQUIRED_FUNCTION_SETTINGS = {
    "build_daily_facts(date,boolean)": ("search_path=public, pg_temp", "statement_timeout=60s"),
    "catch_up_daily_facts(integer)": ("search_path=public, pg_temp", "statement_timeout=60s"),
}

# ตาข่ายจับแผ่น fact ที่ผิด (รอบ N1 · 25 ธ.ค. 2026)
# คำนวณผลตอบแทน 1 วันของแผ่นล่าสุด FACTS_DRIFT_SHEETS แผ่นใหม่จากราคาในฐานตอนนี้
# (RPC facts_drift ใน sql/2026-12-25_n1_settled_prices.sql) · ราคาถูกแก้เองทุกรอบ
# เพราะดึงย้อน 10 วัน แผ่นที่สร้างจากราคาที่ยังไม่นิ่งจึงโผล่เป็นส่วนต่าง
# เกณฑ์ 3 กอง ไม่ใช่ 1: IEF วันขึ้น XD ต้นเดือนคลาดได้ทีละกอง ราว 0.33 จุด
# (วัด 25 ธ.ค.: แผ่นที่ผิดจริงทั้ง 6 แผ่นผิด 17-89 กอง · แผ่นที่ถูกไม่มีแผ่นไหนถึง 3)
# เกณฑ์อยู่ที่นี่ที่เดียว ฟังก์ชันในฐานข้อมูลไม่มีค่าปริยายโดยตั้งใจ
FACTS_DRIFT_SHEETS = 5
FACTS_DRIFT_TOL_PP = 0.05
FACTS_DRIFT_MIN_TICKERS = 3

# One threshold is deliberately NOT here: "are the day's prices complete".
# It lives in SQL, in coverage_report(), because build_daily_facts refuses to
# build a sheet on the same verdict. Two copies of "98% of the median of the
# last 5 trading days" would be free to drift apart, and rule 7.2 (one
# definition, one place) outranks the convention that every threshold in this
# file is a constant at the top. This watchdog reads the verdict, never
# recomputes it.

BANGKOK = timezone(timedelta(hours=7))

THAI_MONTHS = [
    "ม.ค.", "ก.พ.", "มี.ค.", "เม.ย.", "พ.ค.", "มิ.ย.",
    "ก.ค.", "ส.ค.", "ก.ย.", "ต.ค.", "พ.ย.", "ธ.ค.",
]

ALERT = "alert"
NOTE = "note"


@dataclass(frozen=True)
class Finding:
    level: str
    code: str
    text: str


@dataclass
class Snapshot:
    """Everything read from the database, before any judgement is applied."""

    as_of: date | None = None                      # data_as_of()['as_of']
    facts_max: date | None = None                  # max(daily_facts.trade_date)
    integrity: list[dict] = field(default_factory=list)      # run_day/check_name/status/bad_rows
    health_issues: list[dict] = field(default_factory=list)  # data_health_report() rows
    flagged: list[dict] = field(default_factory=list)        # non-ok rows of the latest fetch run
    coverage: dict | None = None                   # coverage_report(as_of): one row, or None
    classification: list[dict] = field(default_factory=list) # latest quarter's rows
    fomc_last: date | None = None                  # max(market_events.event_date) for fomc
    brief_last: dict | None = None                 # latest published daily_brief row
    membership_last: date | None = None            # max(instrument_snapshot.snapshot_date)
    fetch_last_at: datetime | None = None          # max(fetch_log.run_at)
    # function_settings() rows · None = อ่านไม่ได้ (RPC ไม่มี / ไม่มีสิทธิ์ / error)
    # ซึ่งต่างจาก [] และต้องเป็นสัญญาณเตือน ไม่ใช่ความเงียบ
    function_settings: list[dict] | None = None
    # facts_drift() rows · None = อ่านไม่ได้ ต้องเตือน ไม่ใช่เงียบ (เหตุผลเดียวกับข้างบน)
    facts_drift: list[dict] | None = None


# ---------------------------------------------------------------------------
# Formatting helpers
# ---------------------------------------------------------------------------


def thai_date(value: date | None, with_year: bool = False) -> str:
    if value is None:
        return "ไม่มีข้อมูล"
    text = f"{value.day} {THAI_MONTHS[value.month - 1]}"
    return f"{text} {value.year}" if with_year else text


def parse_date(value) -> date | None:
    if value is None or value == "":
        return None
    if isinstance(value, date) and not isinstance(value, datetime):
        return value
    if isinstance(value, datetime):
        return value.date()
    return date.fromisoformat(str(value)[:10])


def parse_dt(value) -> datetime | None:
    if value is None or value == "":
        return None
    if isinstance(value, datetime):
        return value
    text = str(value).replace("Z", "+00:00")
    return datetime.fromisoformat(text)


def quarter_start(day: date) -> date:
    return date(day.year, ((day.month - 1) // 3) * 3 + 1, 1)


# ---------------------------------------------------------------------------
# The checks. Pure functions: data in, findings out. No I/O, no clock.
# ---------------------------------------------------------------------------


def check_data_arrival(as_of: date | None, today: date) -> list[Finding]:
    if as_of is None:
        return [Finding(ALERT, "no_data", "ไม่มีข้อมูลราคาในฐานข้อมูลเลย")]
    age = (today - as_of).days
    if age >= MAX_DATA_AGE_DAYS:
        return [
            Finding(
                ALERT,
                "data_stale",
                f"ไม่มีข้อมูลราคาเข้ามา {age} วันแล้ว (ล่าสุด {thai_date(as_of)})",
            )
        ]
    return []


def check_coverage(coverage: dict | None, as_of: date | None) -> list[Finding]:
    """Did the whole universe actually report a price that day?

    This is the gap that let 2026-11-10 through: every other check asks
    whether the numbers are consistent with each other, and 15/24 = 62.5% is
    perfectly consistent with itself. Completeness is a different question and
    needs a check of its own. The verdict comes from coverage_report() so the
    builder and the watchdog can never disagree about what "complete" means.
    """
    if not coverage or as_of is None:
        return []
    if coverage.get("is_complete"):
        return []
    return [
        Finding(
            ALERT,
            "coverage_incomplete",
            f"ราคาของวันที่ {thai_date(as_of)} มาไม่ครบ — "
            f"{coverage.get('reason') or 'ไม่ทราบรายละเอียด'} "
            f"· แผ่น fact ของวันนั้นจึงยังไม่ถูกสร้าง",
        )
    ]


def check_fact_sheet(facts_max: date | None, as_of: date | None) -> list[Finding]:
    if as_of is None:
        return []  # already reported by check_data_arrival
    if facts_max is None:
        return [Finding(ALERT, "no_facts", "ไม่มี fact sheet เลยสักแผ่น")]
    if facts_max < as_of:
        behind = (as_of - facts_max).days
        return [
            Finding(
                ALERT,
                "facts_behind",
                f"ยังไม่มี fact sheet ของวันที่ {thai_date(as_of)} "
                f"(แผ่นล่าสุด {thai_date(facts_max)} ช้า {behind} วัน)",
            )
        ]
    return []


def check_integrity(rows: list[dict], today: date) -> list[Finding]:
    if not rows:
        return [Finding(ALERT, "integrity_missing", "ไม่มีผลตรวจความถูกต้องเลย")]

    days = [parse_date(r.get("run_at")) for r in rows]
    latest = max(d for d in days if d is not None)
    age = (today - latest).days
    if age >= MAX_INTEGRITY_AGE_DAYS:
        return [
            Finding(
                ALERT,
                "integrity_stale",
                f"ด่านความถูกต้องไม่ได้รันมา {age} วัน (ครั้งล่าสุด {thai_date(latest)})",
            )
        ]

    latest_rows = [r for r, d in zip(rows, days) if d == latest]
    bad = [r for r in latest_rows if r.get("status") != "ok"]
    if bad:
        detail = " · ".join(
            f"{r.get('check_name')} {r.get('bad_rows')} แถว" for r in bad
        )
        return [Finding(ALERT, "integrity_bad", f"ด่านความถูกต้องไม่ผ่าน: {detail}")]
    return []


def check_health_report(rows: list[dict]) -> list[Finding]:
    """data_health_report() returns ONLY problems, so any row is a problem."""
    if not rows:
        return []
    by_issue: dict[str, list[str]] = {}
    for row in rows:
        by_issue.setdefault(str(row.get("issue")), []).append(str(row.get("ticker")))
    label = {"error_streak": "ดึงข้อมูลล้มติดกัน", "stale": "ข้อมูลค้าง"}
    findings = []
    for issue, tickers in sorted(by_issue.items()):
        name = label.get(issue, issue)
        findings.append(
            Finding(
                ALERT,
                f"health_{issue}",
                f"{name} {len(tickers)} กอง: {', '.join(sorted(tickers)[:10])}"
                + (" …" if len(tickers) > 10 else ""),
            )
        )
    return findings


def check_flagged(rows: list[dict]) -> list[Finding]:
    """A flagged row is a >±50% daily move: worth a look, not a breakage."""
    if not rows:
        return []
    tickers = sorted({str(r.get("ticker")) for r in rows})
    return [
        Finding(
            NOTE,
            "flagged",
            f"ราคาผิดปกติถูก flag {len(tickers)} กอง: {', '.join(tickers[:10])}"
            + (" …" if len(tickers) > 10 else ""),
        )
    ]


def check_classification(rows: list[dict], today: date) -> list[Finding]:
    expected = quarter_start(today)
    quarters = [parse_date(r.get("as_of_quarter")) for r in rows]
    latest = max((q for q in quarters if q is not None), default=None)

    if latest is None or latest < expected:
        if (today - expected).days >= CLASSIFICATION_GRACE_DAYS:
            return [
                Finding(
                    ALERT,
                    "classification_missing",
                    f"ยังไม่มีการจัดกลุ่มของไตรมาส {thai_date(expected)} "
                    f"(ล่าสุด {thai_date(latest, with_year=True)})",
                )
            ]
        return []

    latest_rows = [r for r, q in zip(rows, quarters) if q == latest]
    computed = [parse_dt(r.get("computed_at")) for r in latest_rows]
    newest = max((c for c in computed if c is not None), default=None)
    if newest is None or (today - newest.date()).days > CLASSIFICATION_NEWS_DAYS:
        return []  # not news any more

    moved = [
        r
        for r in latest_rows
        if r.get("prev_bucket") and r.get("bucket") != r.get("prev_bucket")
    ]
    return [
        Finding(
            NOTE,
            "classification_new",
            f"จัดกลุ่มไตรมาส {thai_date(latest)} แล้ว: {len(latest_rows)} กอง "
            f"· ย้ายกลุ่ม {len(moved)} กอง",
        )
    ]


def check_fomc_runway(last_fomc: date | None, today: date) -> list[Finding]:
    if last_fomc is None:
        return [Finding(ALERT, "fomc_missing", "ไม่มีปฏิทิน FOMC ในฐานข้อมูล")]
    days_left = (last_fomc - today).days
    if days_left <= FOMC_ALERT_DAYS:
        level = ALERT
    elif days_left <= FOMC_NOTE_DAYS:
        level = NOTE
    else:
        return []
    return [
        Finding(
            level,
            "fomc_runway",
            f"ปฏิทิน FOMC เหลืออีก {days_left} วัน (ถึง {thai_date(last_fomc, with_year=True)}) "
            f"— ต้องเติมปีถัดไป",
        )
    ]


def last_saturday(today: date) -> date:
    """วันเสาร์ล่าสุดที่ถึงแล้ว · ถ้าวันนี้เป็นเสาร์ ตอบวันนี้"""
    return today - timedelta(days=(today.weekday() - 5) % 7)


def check_weekly_brief(brief_last: dict | None, today: date) -> list[Finding]:
    """สัปดาห์ที่จบไปแล้วมีบทสรุปที่เผยแพร่หรือยัง

    บทสรุปเขียนวันเสาร์ และงานที่เขียนมันเป็นสเตปหนึ่งใน daily-fetch ซึ่งถ้า
    รอบวันเสาร์ไม่เดินหรือถูกด่านกัก จะไม่มีอะไรบอกเลยจนกว่าจะมีคนเปิดดู
    วันเสาร์เองยังไม่เตือน เพราะคิวอาจส่งงานตอนบ่ายหรือค่ำ
    """
    if today.weekday() == 5:
        return []
    due = last_saturday(today)
    published = parse_date((brief_last or {}).get("publish_date"))
    if published is None:
        return [Finding(ALERT, "brief_missing", "ยังไม่มีบทสรุปที่เผยแพร่เลยสักฉบับ")]
    if published < due:
        return [Finding(
            ALERT, "brief_stale",
            f"ยังไม่มีบทสรุปของสัปดาห์ที่จบ {thai_date(due)} "
            f"(ฉบับล่าสุดเผยแพร่ {thai_date(published)})",
        )]
    return []


def check_membership_snapshot(latest: date | None, today: date) -> list[Finding]:
    """ประวัติสมาชิกรายวันยังถูกถ่ายอยู่ไหม

    ถ้า pg_cron หยุดเดิน ไม่มีอะไรบอกเลย และรู้ตัวอีกทีคือวันที่ไปเปิดดู
    ประวัติแล้วพบว่ามันขาดช่วง — ซึ่งเป็นวันที่ซื้อคืนไม่ได้แล้ว
    """
    if latest is None:
        return [Finding(ALERT, "snapshot_missing", "ยังไม่มีประวัติสมาชิกเลยสักวัน")]
    age = (today - latest).days
    if age >= MAX_SNAPSHOT_AGE_DAYS:
        return [Finding(
            ALERT, "snapshot_stale",
            f"ไม่มีรูปสมาชิกใหม่ {age} วันแล้ว (ล่าสุด {thai_date(latest)})",
        )]
    return []


def check_fetch_pulse(last_at: datetime | None, now: datetime) -> list[Finding]:
    """รอบดึงข้อมูลยังเดินอยู่ไหม — วัดเป็นชั่วโมงจากการเขียนจริง

    ต่างจาก check_data_arrival ที่ถามว่า "ข้อมูลเก่ากี่วัน" ซึ่งตอบว่าปกติ
    ตลอดวันหยุดยาว · ด่านนี้ถามว่า "รอบล่าสุดเขียนอะไรลงฐานเมื่อไร" ซึ่งเดิน
    ทุกวันไม่ว่าตลาดจะเปิดหรือปิด เพราะสคริปต์ upsert ทุกครั้งที่รัน
    """
    if last_at is None:
        return [Finding(ALERT, "fetch_never", "ไม่มีบันทึกการดึงข้อมูลเลย")]
    gap = (now - last_at).total_seconds() / 3600.0
    if gap >= MAX_FETCH_GAP_HOURS:
        return [Finding(
            ALERT, "fetch_gap",
            f"รอบดึงข้อมูลไม่ได้เขียนอะไรมา {gap:.0f} ชั่วโมง "
            f"(เกิน {MAX_FETCH_GAP_HOURS}) — รอบใดรอบหนึ่งไม่ได้เดิน",
        )]
    return []


def check_function_settings(rows: list[dict] | None) -> list[Finding]:
    """ค่าที่ติดกับฟังก์ชันสร้างแผ่น fact ยังอยู่ครบไหม (กติกา §7.4.1)

    ตอบจากของจริงในฐานข้อมูลทุกเช้า แทนการเชื่อว่าทุกไฟล์ .sql ที่ replace
    ฟังก์ชันพวกนี้จำใส่ `set statement_timeout` ไว้
    """
    if rows is None:
        return [Finding(
            ALERT, "fn_settings_unreadable",
            "อ่านค่าที่ติดกับฟังก์ชันไม่ได้ (RPC function_settings) — "
            "ด่านเพดานเวลาของงานสร้างแผ่น fact ไม่ได้ตรวจวันนี้",
        )]
    have = {r.get("fn"): set(r.get("settings") or []) for r in rows}
    findings: list[Finding] = []
    for fn, needed in REQUIRED_FUNCTION_SETTINGS.items():
        if fn not in have:
            findings.append(Finding(ALERT, "fn_missing", f"ไม่พบฟังก์ชัน {fn} ในฐานข้อมูล"))
            continue
        lost = [s for s in needed if s not in have[fn]]
        if lost:
            findings.append(Finding(
                ALERT, "fn_settings_lost",
                f"{fn} ไม่มี {' · '.join(lost)} แล้ว — มักเกิดจาก create or replace "
                f"· รัน sql/2026-11-18_function_timeout.sql ซ้ำ",
            ))
    return findings


def drifted_sheets(rows: list[dict]) -> list[dict]:
    return [r for r in rows if (r.get("n_drift") or 0) >= FACTS_DRIFT_MIN_TICKERS]


def check_facts_drift(rows: list[dict] | None) -> list[Finding]:
    """แผ่น fact ล่าสุดยังตรงกับราคาในฐานตอนนี้ไหม (รอบ N1)

    ด่านราคานิ่งกันได้เฉพาะแบบที่รู้จัก · ด่านนี้ตอบจากผลลัพธ์ จึงจับแบบที่ยัง
    ไม่รู้จักได้ด้วย (แผ่น 15 ธ.ค. 2026 ดึงหลังตลาดปิด 3 ชม. แล้วยังผิด 17 กอง)
    """
    if rows is None:
        return [Finding(
            ALERT, "facts_drift_unreadable",
            "อ่านผลเทียบแผ่น fact กับราคาไม่ได้ (RPC facts_drift) — "
            "ตาข่ายจับแผ่นผิดไม่ได้ตรวจวันนี้",
        )]
    bad = drifted_sheets(rows)
    if not bad:
        return []
    parts = []
    for r in sorted(bad, key=lambda x: str(x.get("trade_date"))):
        d = parse_date(r.get("trade_date"))
        worst = ""
        if r.get("worst_ticker") is not None and r.get("worst_frozen") is not None \
                and r.get("worst_now") is not None:
            worst = (f" · {r['worst_ticker']} ในแผ่น {float(r['worst_frozen']):+.2f}% "
                     f"ราคาจริง {float(r['worst_now']):+.2f}%")
        parts.append(f"{thai_date(d)} ต่าง {r.get('n_drift')}/{r.get('n_compared')} กอง{worst}")
    return [Finding(
        ALERT, "facts_drift",
        "แผ่น fact ไม่ตรงกับราคาปัจจุบัน: " + " ; ".join(parts)
        + " — แผ่นอาจถูกสร้างจากราคาที่ยังไม่นิ่ง และบทสรุปที่ใช้แผ่นนั้นอาจผิดตาม",
    )]


def build_findings(snapshot: Snapshot, today: date, now: datetime) -> list[Finding]:
    """`now` เป็นอาร์กิวเมนต์ ไม่ใช่ `datetime.now()` ข้างใน

    ทั้งไฟล์นี้ตั้งใจให้ด่านเป็นฟังก์ชันบริสุทธิ์ ข้อมูลเข้า ผลออก ไม่มี I/O
    ไม่มีนาฬิกา · ด่านท่อข้อมูลต้องรู้เวลาปัจจุบัน จึงรับมาเป็นพารามิเตอร์
    """
    findings: list[Finding] = []
    findings += check_data_arrival(snapshot.as_of, today)

    # When the prices are incomplete, the missing sheet is the completeness
    # gate doing its job, not a second fault. Report the cause once rather
    # than sending two alerts about the same morning.
    coverage = check_coverage(snapshot.coverage, snapshot.as_of)
    findings += coverage
    if not coverage:
        findings += check_fact_sheet(snapshot.facts_max, snapshot.as_of)
    findings += check_integrity(snapshot.integrity, today)
    findings += check_health_report(snapshot.health_issues)
    findings += check_flagged(snapshot.flagged)
    findings += check_classification(snapshot.classification, today)
    findings += check_fomc_runway(snapshot.fomc_last, today)
    findings += check_weekly_brief(snapshot.brief_last, today)
    findings += check_membership_snapshot(snapshot.membership_last, today)
    findings += check_fetch_pulse(snapshot.fetch_last_at, now)
    findings += check_function_settings(snapshot.function_settings)
    findings += check_facts_drift(snapshot.facts_drift)
    return findings


def integrity_summary(rows: list[dict]) -> str:
    if not rows:
        return "ความถูกต้อง —"
    days = [parse_date(r.get("run_at")) for r in rows]
    latest = max((d for d in days if d is not None), default=None)
    latest_rows = [r for r, d in zip(rows, days) if d == latest]
    ok = sum(1 for r in latest_rows if r.get("status") == "ok")
    return f"ความถูกต้อง {ok}/{len(latest_rows)}"


def coverage_summary(coverage: dict | None) -> str:
    """Printed every day even when fine: a number that drifts down over weeks
    would never trip a single-day threshold, but a person reading the same
    line each morning will notice it."""
    if not coverage or coverage.get("n_priced") is None:
        return "ราคา —"
    baseline = coverage.get("baseline")
    if not baseline:
        return f"ราคา {coverage['n_priced']} กอง"
    return f"ราคา {coverage['n_priced']}/{baseline}"


def pipeline_summary(snapshot: Snapshot, now: datetime) -> str:
    """ค่าของสามด่านท่อข้อมูลและด่าน proconfig · พิมพ์ทุกวันแม้ไม่มีปัญหา

    ด่านพวกนี้พูดเฉพาะตอนชนเกณฑ์ · ตัวเลขที่ค่อย ๆ แย่ลงจะไม่มีวันชน แต่คน
    ที่อ่านบรรทัดเดิมทุกเช้าจะเห็นเอง (ข้อ 8.27.6) · ไม่มีข้อมูล = ขีด ไม่เดาเลข
    """
    published = parse_date((snapshot.brief_last or {}).get("publish_date"))
    brief = f"บทสรุป {thai_date(published)}" if published else "บทสรุป —"
    member = (f"สมาชิก {thai_date(snapshot.membership_last)}"
              if snapshot.membership_last else "สมาชิก —")
    if snapshot.fetch_last_at is None:
        fetch = "ดึงล่าสุด —"
    else:
        gap = (now - snapshot.fetch_last_at).total_seconds() / 3600.0
        fetch = f"ดึงล่าสุด {gap:.0f} ชม.ก่อน"
    if snapshot.function_settings is None:
        timeout = "timeout —"
    else:
        have = {r.get("fn"): set(r.get("settings") or []) for r in snapshot.function_settings}
        ok = sum(1 for fn, needed in REQUIRED_FUNCTION_SETTINGS.items()
                 if fn in have and set(needed) <= have[fn])
        timeout = f"timeout {ok}/{len(REQUIRED_FUNCTION_SETTINGS)}"
    if snapshot.facts_drift is None:
        sheets = "แผ่นตรงราคา —"
    else:
        n = len(snapshot.facts_drift)
        sheets = f"แผ่นตรงราคา {n - len(drifted_sheets(snapshot.facts_drift))}/{n}"
    return f"{brief} · {member} · {fetch} · {timeout} · {sheets}"


def format_message(snapshot: Snapshot, findings: list[Finding], now: datetime) -> str:
    today = now.date()
    alerts = [f for f in findings if f.level == ALERT]
    notes = [f for f in findings if f.level == NOTE]
    stamp = f"{thai_date(today)} {now.strftime('%H:%M')} น."

    if not alerts:
        facts_ok = snapshot.facts_max is not None and snapshot.as_of == snapshot.facts_max
        line = (
            f"✅ {stamp} · ข้อมูล {thai_date(snapshot.as_of)} · "
            f"{coverage_summary(snapshot.coverage)} · "
            f"{'fact sheet ครบ' if facts_ok else 'fact sheet ไม่ครบ'} · "
            f"{integrity_summary(snapshot.integrity)} · flagged {len(snapshot.flagged)} · "
            f"{pipeline_summary(snapshot, now)}"
        )
        if notes:
            line += "\n\n" + "\n".join(f"ℹ️ {n.text}" for n in notes)
        return line

    parts = [f"⚠️ Quant Dashboard — {stamp}", ""]
    parts += [f"• {a.text}" for a in alerts]
    if notes:
        parts += [""] + [f"ℹ️ {n.text}" for n in notes]
    parts += ["", f"ข้อมูลล่าสุดในฐานข้อมูล {thai_date(snapshot.as_of)}"]
    return "\n".join(parts)


# ---------------------------------------------------------------------------
# Reading the database (the only impure part)
# ---------------------------------------------------------------------------


def read_snapshot(client) -> Snapshot:
    snapshot = Snapshot()

    as_of_payload = client.rpc("data_as_of", {}).execute().data or {}
    if isinstance(as_of_payload, list):  # PostgREST returns a bare value or a list
        as_of_payload = as_of_payload[0] if as_of_payload else {}
    snapshot.as_of = parse_date(as_of_payload.get("as_of"))

    snapshot.health_issues = client.rpc("data_health_report", {}).execute().data or []

    if snapshot.as_of is not None:
        coverage = (
            client.rpc("coverage_report", {"p_date": snapshot.as_of.isoformat()})
            .execute()
            .data
            or []
        )
        if isinstance(coverage, list):
            coverage = coverage[0] if coverage else None
        snapshot.coverage = coverage

    facts = (
        client.table("daily_facts")
        .select("trade_date")
        .order("trade_date", desc=True)
        .limit(1)
        .execute()
        .data
        or []
    )
    snapshot.facts_max = parse_date(facts[0]["trade_date"]) if facts else None

    snapshot.integrity = (
        client.table("integrity_log")
        .select("run_at,check_name,status,bad_rows")
        .order("run_at", desc=True)
        .limit(20)
        .execute()
        .data
        or []
    )

    last_fetch = (
        client.table("fetch_log")
        .select("run_at")
        .order("run_at", desc=True)
        .limit(1)
        .execute()
        .data
    )
    if last_fetch:
        snapshot.fetch_last_at = parse_dt(last_fetch[0]["run_at"])
        day = parse_date(last_fetch[0]["run_at"])
        rows = (
            client.table("fetch_log")
            .select("run_at,status,message,instruments(ticker)")
            .neq("status", "ok")
            .gte("run_at", day.isoformat())
            .limit(50)
            .execute()
            .data
            or []
        )
        snapshot.flagged = [
            {"ticker": (r.get("instruments") or {}).get("ticker"), "status": r.get("status")}
            for r in rows
        ]

    snapshot.classification = (
        client.table("instrument_classification")
        .select("as_of_quarter,computed_at,bucket,prev_bucket")
        .order("as_of_quarter", desc=True)
        .limit(200)
        .execute()
        .data
        or []
    )

    brief = (
        client.table("daily_brief")
        .select("publish_date,trade_date,status")
        .eq("status", "published")
        .order("publish_date", desc=True)
        .limit(1)
        .execute()
        .data
        or []
    )
    snapshot.brief_last = brief[0] if brief else None

    membership = (
        client.table("instrument_snapshot")
        .select("snapshot_date")
        .order("snapshot_date", desc=True)
        .limit(1)
        .execute()
        .data
        or []
    )
    snapshot.membership_last = (
        parse_date(membership[0]["snapshot_date"]) if membership else None
    )

    fomc = (
        client.table("market_events")
        .select("event_date")
        .eq("event_type", "fomc")
        .order("event_date", desc=True)
        .limit(1)
        .execute()
        .data
    )
    snapshot.fomc_last = parse_date(fomc[0]["event_date"]) if fomc else None

    snapshot.function_settings = read_function_settings(client)
    snapshot.facts_drift = read_facts_drift(client)

    return snapshot


def read_function_settings(client) -> list[dict] | None:
    """อ่าน function_settings() · อ่านไม่ได้ต้องไม่ทำให้ watchdog ทั้งตัวล้ม

    ด่านอื่นยังต้องรายงาน · คืน None แล้วให้ check_function_settings ส่งเตือน
    แทนความเงียบ (เช่นวันที่โค้ดนี้ merge แล้วแต่ไฟล์ .sql ยังไม่ได้รัน)
    """
    try:
        return client.rpc("function_settings", {}).execute().data or []
    except Exception as exc:  # noqa: BLE001 — ทุกความล้มเหลวมีผลเท่ากัน: อ่านไม่ได้
        print(f"function_settings unreadable: {exc}", file=sys.stderr)
        return None


def read_facts_drift(client) -> list[dict] | None:
    """อ่าน facts_drift() · อ่านไม่ได้คืน None ให้ด่านเตือน (เช่นโค้ด merge ก่อนรัน .sql)"""
    try:
        return client.rpc("facts_drift", {
            "p_sheets": FACTS_DRIFT_SHEETS, "p_tol_pp": FACTS_DRIFT_TOL_PP,
        }).execute().data or []
    except Exception as exc:  # noqa: BLE001 — ทุกความล้มเหลวมีผลเท่ากัน: อ่านไม่ได้
        print(f"facts_drift unreadable: {exc}", file=sys.stderr)
        return None


def get_client():
    from supabase import create_client

    url = os.environ.get("SUPABASE_URL")
    key = os.environ.get("SUPABASE_SERVICE_ROLE_KEY")
    if not url or not key:
        sys.exit("ERROR: SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY must be set.")
    return create_client(url, key)


def main() -> int:
    parser = argparse.ArgumentParser(description="Check dashboard health and report.")
    parser.add_argument(
        "--dry-run", action="store_true", help="print the message instead of sending"
    )
    args = parser.parse_args()

    now = datetime.now(BANGKOK)
    snapshot = read_snapshot(get_client())
    findings = build_findings(snapshot, now.date(), now)
    message = format_message(snapshot, findings, now)

    print(message)
    if args.dry_run:
        return 0

    from notify import NotifyError, send

    try:
        send(message)
    except NotifyError as exc:
        # Failing the step makes GitHub e-mail the owner -- the backstop for a
        # notifier that cannot notify.
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    sys.exit(main())
