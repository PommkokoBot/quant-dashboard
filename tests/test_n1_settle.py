"""รอบ N1 (25 ธ.ค. 2026) — ราคาที่ยังไม่นิ่งต้องไม่เข้าแผ่น fact

สามส่วนที่ทดสอบที่นี่:
  1. scripts/fetch_prices.py ไม่เขียนบาร์ของวันที่ยังไม่นิ่ง และประทับ fetched_at ทุกแถว
  2. กติกา "16:00 นิวยอร์ก + 6 ชม." ใน Python ตรงกับใน SQL (price_settle_time)
     — กติกาเดียวที่อยู่สองที่ (claude/lessons.md ข้อ 5) · ไฟล์นี้คือตัวกันไม่ให้มัน drift
  3. scripts/brief.py: เหตุผลปฏิเสธใหม่ · --trade-date · ฉบับที่ตกด่านไม่ทับฉบับที่เผยแพร่

ส่วนของฐานข้อมูลทดสอบใน tests/sql/n1_settle/ (CI: sql-tests.yml)
"""
from __future__ import annotations

import os
import re
import sys
from datetime import date, datetime, timezone
from pathlib import Path
from unittest.mock import patch

import pandas as pd
import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

import fetch_prices as fp  # noqa: E402
import brief as brief_main  # noqa: E402

SQL_FILE = ROOT / "sql" / "2026-12-25_n1_settled_prices.sql"


def utc(*a) -> datetime:
    return datetime(*a, tzinfo=timezone.utc)


def frame(days: list[str]) -> pd.DataFrame:
    idx = pd.to_datetime(days)
    n = len(days)
    return pd.DataFrame({"Open": [100.0] * n, "High": [101.0] * n, "Low": [99.0] * n,
                         "Close": [100.0] * n, "Adj Close": [100.0] * n,
                         "Volume": [1000] * n}, index=idx)


# --------------------------------------------------------------------------
# 1. เวลานิ่ง
# --------------------------------------------------------------------------

def test_settle_time_winter_is_03_utc_next_day():
    assert fp.settle_time(date(2026, 12, 11)) == utc(2026, 12, 12, 3, 0)


def test_settle_time_summer_follows_daylight_saving():
    assert fp.settle_time(date(2026, 7, 15)) == utc(2026, 7, 16, 2, 0)


def test_settle_time_around_the_clock_change():
    # สหรัฐฯ กลับเป็นเวลามาตรฐานวันอาทิตย์ 1 พ.ย. 2026
    assert fp.settle_time(date(2026, 10, 30)) == utc(2026, 10, 31, 2, 0)
    assert fp.settle_time(date(2026, 11, 2)) == utc(2026, 11, 3, 3, 0)


@pytest.mark.parametrize("fetched_at,kept", [
    (utc(2026, 12, 8, 15, 6), False),   # 8 ธ.ค. 2026 ของจริง: ตลาดเปิดอยู่
    (utc(2026, 12, 9, 0, 10), False),   # แบบ 15 ธ.ค.: ปิดแล้ว 3 ชม. ยังไม่นับ
    (utc(2026, 12, 9, 2, 59), False),
    (utc(2026, 12, 9, 3, 0), True),     # ตรงเวลาพอดีนับว่านิ่ง (เหมือน >= ใน SQL)
    (utc(2026, 12, 9, 11, 0), True),    # รอบปกติราว 11 UTC
])
def test_drop_unsettled_keeps_only_settled_days(fetched_at, kept):
    df, dropped = fp.drop_unsettled(frame(["2026-12-07", "2026-12-08"]), fetched_at)
    assert list(df.index.strftime("%Y-%m-%d")) == (["2026-12-07", "2026-12-08"] if kept else ["2026-12-07"])
    assert dropped == ([] if kept else ["2026-12-08"])


def test_drop_unsettled_handles_an_empty_frame():
    df, dropped = fp.drop_unsettled(pd.DataFrame(), utc(2026, 12, 9))
    assert df.empty and dropped == []


@patch("fetch_prices.yf.download")
def test_fetch_yf_history_never_returns_the_session_in_progress(mock_download):
    mock_download.return_value = frame(["2026-12-07", "2026-12-08"])
    df = fp.fetch_yf_history("SPY", "2026-11-28", False, now=utc(2026, 12, 8, 15, 6))
    assert list(df.index.strftime("%Y-%m-%d")) == ["2026-12-07"]


@patch("fetch_prices.yf.download")
def test_fetch_yf_history_full_history_is_filtered_too(mock_download):
    # ticker_change.py ดึงแบบ full history ผ่านฟังก์ชันเดียวกัน
    mock_download.return_value = frame(["2026-12-07", "2026-12-08"])
    df = fp.fetch_yf_history("SPY", None, True, now=utc(2026, 12, 8, 15, 6))
    assert len(df) == 1


# --------------------------------------------------------------------------
# 1b. fetched_at
# --------------------------------------------------------------------------

def test_every_row_carries_the_given_fetched_at():
    stamp = utc(2026, 12, 25, 11, 7)
    rows, _ = fp.build_rows_and_flags(1, frame(["2026-12-23", "2026-12-24"]), None, fetched_at=stamp)
    assert [r["fetched_at"] for r in rows] == [stamp.isoformat()] * 2


def test_fetched_at_defaults_to_now_in_utc():
    before = datetime.now(timezone.utc)
    rows, _ = fp.build_rows_and_flags(1, frame(["2026-12-23"]), None)
    stamped = datetime.fromisoformat(rows[0]["fetched_at"])
    assert stamped.tzinfo is not None
    assert before <= stamped <= datetime.now(timezone.utc)


# --------------------------------------------------------------------------
# 2. Python กับ SQL ใช้กติกาเดียวกัน
# --------------------------------------------------------------------------

def _sql_settle_body() -> str:
    text = SQL_FILE.read_text(encoding="utf-8")
    m = re.search(r"create or replace function public\.price_settle_time\(p_date date\)"
                  r".*?as \$fn\$(.*?)\$fn\$;", text, re.S)
    assert m, "หา price_settle_time ในไฟล์ SQL ไม่เจอ"
    return m.group(1)


def test_sql_and_python_agree_on_the_close():
    body = _sql_settle_body()
    hh, mm = re.search(r"time '(\d\d):(\d\d)'", body).groups()
    assert (int(hh), int(mm)) == (fp.SETTLE_CLOSE.hour, fp.SETTLE_CLOSE.minute)


def test_sql_and_python_agree_on_the_time_zone():
    assert re.search(r"at time zone '([^']+)'", _sql_settle_body()).group(1) == fp.SETTLE_TZ


def test_sql_and_python_agree_on_the_buffer():
    hours = int(re.search(r"interval '(\d+) hours'", _sql_settle_body()).group(1))
    assert hours == fp.SETTLE_BUFFER_HOURS


def test_watchdog_reads_the_drift_function_the_sql_file_creates():
    text = SQL_FILE.read_text(encoding="utf-8")
    assert "create or replace function public.facts_drift(p_sheets integer, p_tol_pp double precision)" in text


# --------------------------------------------------------------------------
# 3. brief.py
# --------------------------------------------------------------------------

def test_unsettled_refusal_is_by_design_not_a_failure():
    assert brief_main.refusal_is_by_design(
        "ราคายังไม่นิ่ง · นิ่งแล้ว 0/93 กอง · ต้องถูกดึงหลัง 2026-12-12 03:00 UTC"
        " — ยังไม่สร้างแผ่น รอรอบถัดไป")
    assert not brief_main.refusal_is_by_design("permission denied for function build_daily_facts")


def test_sql_refusal_text_starts_with_the_prefix_brief_py_knows():
    text = SQL_FILE.read_text(encoding="utf-8")
    m = re.search(r"reason := '(ราคายังไม่นิ่ง)[^']*'", text)
    assert m and any(m.group(1).startswith(p) for p in brief_main.BY_DESIGN_PREFIXES)


@pytest.mark.parametrize("args,expected", [
    ([], None),
    (["--force"], None),
    (["--trade-date", "2026-12-11", "--force"], "2026-12-11"),
    (["--force", "--trade-date=2026-12-11"], "2026-12-11"),
])
def test_parse_trade_date_arg(args, expected):
    assert brief_main.parse_trade_date_arg(args) == expected


@pytest.mark.parametrize("bad", [["--trade-date", "11/12/2026"], ["--trade-date"], ["--trade-date="]])
def test_parse_trade_date_arg_rejects_garbage(bad):
    with pytest.raises(SystemExit):
        brief_main.parse_trade_date_arg(bad)


@pytest.mark.parametrize("prior,status,keep", [
    ({"id": 1, "status": "published"}, "held", True),
    ({"id": 1, "status": "published"}, "published", False),
    ({"id": 1, "status": "held"}, "held", False),
    (None, "held", False),
])
def test_keeps_published(prior, status, keep):
    assert brief_main.keeps_published(prior, status) is keep


class _FixedStamp:
    def strftime(self, fmt: str) -> str:
        return "25 Dec 14:31"


class _FixedClock:
    """แทน datetime ในโมดูล brief เฉพาะตอนเรียก main() · คืนเวลาที่จัดรูปได้ทุกระบบ"""

    @staticmethod
    def now(tz=None):
        return _FixedStamp()


class _Main:
    """ปะทุกอย่างรอบ main() ให้เหลือแค่ทางเดินของการตัดสินใจ"""

    def __init__(self, monkeypatch, prior, findings, argv):
        self.stored, self.sent, self.dates = [], [], []
        m = monkeypatch
        m.setattr(sys, "argv", ["brief.py", *argv])
        m.setenv("GEMINI_API_KEY", "x")
        m.setattr(brief_main, "client", lambda: object())
        m.setattr(brief_main, "latest_trade_date", lambda sb: "2026-12-24")
        m.setattr(brief_main, "existing_brief", lambda sb, d: (self.dates.append(d), prior)[1])
        m.setattr(brief_main, "ensure_sheet", lambda sb, d: ({"meta": {}, "groups": {}}, "มีอยู่แล้ว"))
        m.setattr(brief_main.bg, "gate0_sheet", lambda *a, **k: [])
        m.setattr(brief_main.bf, "missing_groups", lambda s: [])
        m.setattr(brief_main.bf, "select_facts", lambda s: type("S", (), {"facts": [], "universe": set()})())
        m.setattr(brief_main.bp, "build_user", lambda sel: "u")
        m.setattr(brief_main, "call_model", lambda *a, **k: ("{}", "model-x"))
        m.setattr(brief_main, "extract_json", lambda raw: {})
        m.setattr(brief_main.bg, "validate", lambda r, s: findings)
        m.setattr(brief_main.bg, "to_text", lambda r: "เนื้อ")
        m.setattr(brief_main, "store", lambda sb, d, row, ex: self.stored.append((d, row["status"])))
        m.setattr(brief_main.notify, "send", lambda text: self.sent.append(text))
        # บรรทัดท้าย main() ใช้ strftime('%-d ...') ซึ่งใช้ได้บน Linux (runner จริง)
        # แต่ Windows ไม่รองรับ · ปะนาฬิกาไว้ให้เทสต์นี้ไม่ขึ้นกับระบบปฏิบัติการ
        m.setattr(brief_main, "datetime", _FixedClock)


def test_forced_rerun_that_fails_the_gates_leaves_the_published_brief_alone(monkeypatch):
    finding = next(iter(_findings_like()))
    run = _Main(monkeypatch, {"id": 7, "status": "published"}, [finding],
                ["--force", "--trade-date", "2026-12-11"])
    assert brief_main.main() == 0
    assert run.stored == []                       # ไม่เขียนทับ
    assert run.dates == ["2026-12-11"]            # ใช้วันที่ที่สั่ง ไม่ใช่วันล่าสุด
    assert run.sent and "ไม่ถูกแตะ" in run.sent[0]


def test_forced_rerun_that_passes_replaces_the_published_brief(monkeypatch):
    run = _Main(monkeypatch, {"id": 7, "status": "published"}, [],
                ["--force", "--trade-date", "2026-12-11"])
    assert brief_main.main() == 0
    assert run.stored == [("2026-12-11", "published")]


def test_without_trade_date_the_latest_day_is_used(monkeypatch):
    run = _Main(monkeypatch, None, [], [])
    assert brief_main.main() == 0
    assert run.stored == [("2026-12-24", "published")]


def _findings_like():
    """Finding จริงหนึ่งตัว สร้างจากฟิลด์ที่ dataclass ของ brief_gates ต้องการ"""
    fields = brief_main.bg.Finding.__dataclass_fields__
    yield brief_main.bg.Finding(**{name: "x" for name in fields})
