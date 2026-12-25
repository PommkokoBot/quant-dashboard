#!/usr/bin/env python3
"""
Tests for the watchdog's judgement logic.

Every check is a pure function, so these tests need no database and no
network: they feed in a shaped snapshot and assert on the findings. Each check
is tested on BOTH sides of its threshold -- a test suite that only ever sees
healthy input cannot tell a working watchdog from one that always returns "ok".

Run:  pytest tests/test_watchdog.py -q
Prove it can fail:  python tests/mutate_watchdog.py
"""
from __future__ import annotations

import os
import sys
from datetime import date, datetime, timedelta, timezone

import pytest

sys.path.insert(
    0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "scripts")
)

import notify  # noqa: E402
import watchdog as wd  # noqa: E402

thai_day = wd.thai_date

TODAY = date(2026, 11, 9)          # a Monday
AS_OF = date(2026, 11, 6)          # the Friday before
NOW = datetime(2026, 11, 9, 15, 42, tzinfo=wd.BANGKOK)


def integrity_rows(day: date, bad: dict | None = None) -> list[dict]:
    names = [
        "adjustment_consistency",
        "bars_ahead_of_spy",
        "impossible_bars",
        "missing_trading_days",
        "nulls",
        "zero_volume_recent",
    ]
    rows = [
        {"run_at": f"{day.isoformat()}T01:00:00.247453+00:00",
         "check_name": n, "status": "ok", "bad_rows": 0}
        for n in names
    ]
    if bad:
        for row in rows:
            if row["check_name"] == bad["check_name"]:
                row.update(status="bad", bad_rows=bad["bad_rows"])
    return rows


def classification_rows(quarter: date, computed: date, moved: int = 0, total: int = 93):
    rows = []
    for i in range(total):
        bucket = "high_beta"
        prev = "high_beta" if i >= moved else "market_beta"
        rows.append({
            "as_of_quarter": quarter.isoformat(),
            "computed_at": f"{computed.isoformat()}T02:00:00+00:00",
            "bucket": bucket,
            "prev_bucket": prev,
        })
    return rows


def coverage_row(n: int = 93, baseline: int = 93, complete: bool = True) -> dict:
    """One row of coverage_report(), shaped as PostgREST returns it."""
    pct = round(100.0 * n / baseline, 1) if baseline else None
    return {
        "trade_date": AS_OF.isoformat(),
        "n_priced": n,
        "baseline": baseline,
        "pct": pct,
        "is_complete": complete,
        "reason": (f"ครบ — {n} กอง จากค่าปกติ {baseline} ({pct}%)" if complete
                   else f"ไม่ครบ — {n} กอง จากค่าปกติ {baseline} ({pct}%) · ขั้นต่ำ 98.0%"),
    }


def function_settings_rows(**overrides) -> list[dict]:
    """แถวของ function_settings() ตามรูปที่ PostgREST คืน · ค่าตั้งต้น = ของ prod 24 ธ.ค."""
    rows = {
        "build_daily_facts(date,boolean)": ["search_path=public, pg_temp", "statement_timeout=60s"],
        "catch_up_daily_facts(integer)": ["search_path=public, pg_temp", "statement_timeout=60s"],
        "data_as_of()": ["search_path=public, pg_temp"],
    }
    rows.update(overrides)
    return [{"fn": fn, "settings": st} for fn, st in rows.items() if st is not None]


def facts_drift_rows(**drift) -> list[dict]:
    """แถวของ facts_drift(5, 0.05) ตามรูปที่ PostgREST คืน · ค่าตั้งต้น = 5 แผ่นที่ตรงราคา
    drift={"2026-11-05": 74} ทำให้แผ่นวันนั้นต่าง 74 กอง"""
    days = ["2026-11-06", "2026-11-05", "2026-11-04", "2026-11-03", "2026-11-02"]
    rows = []
    for d in days:
        n = drift.get(d, 0)
        rows.append({"trade_date": d, "n_compared": 93, "n_drift": n,
                     "max_diff_pp": 1.12 if n else 0.0, "worst_ticker": "VNQ",
                     "worst_frozen": -1.23 if n else -1.84, "worst_now": -1.84})
    return rows


def healthy_snapshot() -> wd.Snapshot:
    return wd.Snapshot(
        as_of=AS_OF,
        facts_max=AS_OF,
        coverage=coverage_row(),
        integrity=integrity_rows(TODAY),
        health_issues=[],
        flagged=[],
        classification=classification_rows(date(2026, 10, 1), date(2026, 10, 1)),
        fomc_last=date(2027, 12, 8),
        # TODAY คือจันทร์ 9 พ.ย. · เสาร์ที่จบไปแล้วคือ 7 พ.ย.
        brief_last={"publish_date": "2026-11-07", "trade_date": "2026-11-06",
                    "status": "published"},
        membership_last=TODAY,
        fetch_last_at=datetime(2026, 11, 9, 4, 30, tzinfo=timezone.utc),
        function_settings=function_settings_rows(),
        facts_drift=facts_drift_rows(),
    )


# --------------------------------------------------------------------------
# A healthy day produces nothing to report
# --------------------------------------------------------------------------


def test_healthy_snapshot_has_no_findings():
    assert wd.build_findings(healthy_snapshot(), TODAY, NOW) == []


def test_healthy_message_is_the_one_line_heartbeat():
    snap = healthy_snapshot()
    message = wd.format_message(snap, wd.build_findings(snap, TODAY, NOW), NOW)
    assert message.startswith("✅")
    assert "fact sheet ครบ" in message
    assert "ความถูกต้อง 6/6" in message
    assert "\n" not in message          # genuinely one line when all is well


# --------------------------------------------------------------------------
# 1. price data arriving at all
# --------------------------------------------------------------------------


@pytest.mark.parametrize(
    "age,expect_alert",
    [(0, False), (3, False), (4, False), (5, True), (9, True)],
)
def test_data_arrival_threshold(age, expect_alert):
    findings = wd.check_data_arrival(TODAY - timedelta(days=age), TODAY)
    assert bool(findings) is expect_alert
    if expect_alert:
        assert findings[0].level == wd.ALERT


def test_data_arrival_with_no_data_at_all():
    findings = wd.check_data_arrival(None, TODAY)
    assert [f.code for f in findings] == ["no_data"]


# --------------------------------------------------------------------------
# 2. fact sheet keeping up with the price data
# --------------------------------------------------------------------------


def test_fact_sheet_in_sync_is_silent():
    assert wd.check_fact_sheet(AS_OF, AS_OF) == []


def test_fact_sheet_one_day_behind_alerts():
    findings = wd.check_fact_sheet(AS_OF - timedelta(days=1), AS_OF)
    assert [f.code for f in findings] == ["facts_behind"]
    assert "ช้า 1 วัน" in findings[0].text


def test_fact_sheet_missing_entirely_alerts():
    assert [f.code for f in wd.check_fact_sheet(None, AS_OF)] == ["no_facts"]


def test_fact_sheet_silent_when_there_is_no_price_data_to_compare():
    # check_data_arrival already reports that case; don't say it twice.
    assert wd.check_fact_sheet(None, None) == []


# --------------------------------------------------------------------------
# 3. integrity checks
# --------------------------------------------------------------------------


def test_integrity_all_green_is_silent():
    assert wd.check_integrity(integrity_rows(TODAY), TODAY) == []


def test_integrity_failure_is_named_in_the_message():
    rows = integrity_rows(TODAY, bad={"check_name": "missing_trading_days", "bad_rows": 12})
    findings = wd.check_integrity(rows, TODAY)
    assert [f.code for f in findings] == ["integrity_bad"]
    assert "missing_trading_days" in findings[0].text
    assert "12" in findings[0].text


def test_integrity_yesterday_is_still_fine():
    assert wd.check_integrity(integrity_rows(TODAY - timedelta(days=1)), TODAY) == []


def test_integrity_two_days_old_means_the_job_stopped():
    findings = wd.check_integrity(integrity_rows(TODAY - timedelta(days=2)), TODAY)
    assert [f.code for f in findings] == ["integrity_stale"]


def test_integrity_empty_table_alerts():
    assert [f.code for f in wd.check_integrity([], TODAY)] == ["integrity_missing"]


def test_integrity_only_judges_the_latest_run():
    # An old failure that has since been fixed must not keep alerting.
    rows = integrity_rows(TODAY - timedelta(days=1),
                          bad={"check_name": "nulls", "bad_rows": 5}) + integrity_rows(TODAY)
    assert wd.check_integrity(rows, TODAY) == []


# --------------------------------------------------------------------------
# 4. per-instrument health (data_health_report)
# --------------------------------------------------------------------------


def test_health_report_empty_means_healthy():
    assert wd.check_health_report([]) == []


def test_health_report_groups_by_issue():
    rows = [
        {"ticker": "SPY", "issue": "stale"},
        {"ticker": "QQQ", "issue": "stale"},
        {"ticker": "GLD", "issue": "error_streak"},
    ]
    findings = wd.check_health_report(rows)
    codes = sorted(f.code for f in findings)
    assert codes == ["health_error_streak", "health_stale"]
    assert all(f.level == wd.ALERT for f in findings)
    stale = next(f for f in findings if f.code == "health_stale")
    assert "QQQ" in stale.text and "SPY" in stale.text


def test_health_report_truncates_a_long_ticker_list():
    rows = [{"ticker": f"T{i:02d}", "issue": "stale"} for i in range(15)]
    text = wd.check_health_report(rows)[0].text
    assert "15 กอง" in text
    assert text.endswith("…")


# --------------------------------------------------------------------------
# 5. flagged prices -- a note, never an alert
# --------------------------------------------------------------------------


def test_flagged_empty_is_silent():
    assert wd.check_flagged([]) == []


def test_flagged_is_a_note_not_an_alert():
    findings = wd.check_flagged([{"ticker": "BNO", "status": "flagged"}])
    assert findings[0].level == wd.NOTE
    assert "BNO" in findings[0].text


def test_notes_alone_do_not_turn_the_message_into_a_warning():
    snap = healthy_snapshot()
    snap.flagged = [{"ticker": "BNO", "status": "flagged"}]
    message = wd.format_message(snap, wd.build_findings(snap, TODAY, NOW), NOW)
    assert message.startswith("✅")
    assert "BNO" in message


# --------------------------------------------------------------------------
# 6. quarterly classification
# --------------------------------------------------------------------------


def test_classification_fresh_quarter_is_reported_once_with_the_move_count():
    rows = classification_rows(date(2026, 10, 1), date(2026, 10, 2), moved=7)
    findings = wd.check_classification(rows, date(2026, 10, 5))
    assert [f.code for f in findings] == ["classification_new"]
    assert findings[0].level == wd.NOTE
    assert "ย้ายกลุ่ม 7 กอง" in findings[0].text


def test_classification_stops_being_news_after_a_week():
    rows = classification_rows(date(2026, 10, 1), date(2026, 10, 2), moved=7)
    assert wd.check_classification(rows, date(2026, 10, 20)) == []


def test_classification_missing_inside_the_grace_period_is_silent():
    rows = classification_rows(date(2026, 7, 1), date(2026, 7, 2))
    assert wd.check_classification(rows, date(2026, 10, 3)) == []


def test_classification_missing_after_the_grace_period_alerts():
    rows = classification_rows(date(2026, 7, 1), date(2026, 7, 2))
    findings = wd.check_classification(rows, date(2026, 10, 12))
    assert [f.code for f in findings] == ["classification_missing"]
    assert findings[0].level == wd.ALERT


def test_quarter_start():
    assert wd.quarter_start(date(2026, 11, 8)) == date(2026, 10, 1)
    assert wd.quarter_start(date(2026, 1, 1)) == date(2026, 1, 1)
    assert wd.quarter_start(date(2026, 6, 30)) == date(2026, 4, 1)


# --------------------------------------------------------------------------
# 7. FOMC calendar runway
# --------------------------------------------------------------------------


@pytest.mark.parametrize(
    "days_left,level",
    [(400, None), (200, None), (150, wd.NOTE), (90, wd.NOTE), (60, wd.ALERT), (5, wd.ALERT)],
)
def test_fomc_runway_levels(days_left, level):
    findings = wd.check_fomc_runway(TODAY + timedelta(days=days_left), TODAY)
    if level is None:
        assert findings == []
    else:
        assert findings[0].level == level


def test_fomc_missing_alerts():
    assert [f.code for f in wd.check_fomc_runway(None, TODAY)] == ["fomc_missing"]


# --------------------------------------------------------------------------
# Message shape
# --------------------------------------------------------------------------


def test_alert_message_lists_every_alert():
    snap = healthy_snapshot()
    snap.facts_max = AS_OF - timedelta(days=1)
    snap.integrity = integrity_rows(TODAY, bad={"check_name": "nulls", "bad_rows": 3})
    message = wd.format_message(snap, wd.build_findings(snap, TODAY, NOW), NOW)
    assert message.startswith("⚠️")
    assert "fact sheet" in message
    assert "nulls" in message
    assert "9 พ.ย. 15:42 น." in message


def test_thai_date_formatting():
    assert wd.thai_date(date(2026, 11, 6)) == "6 พ.ย."
    assert wd.thai_date(date(2027, 12, 8), with_year=True) == "8 ธ.ค. 2027"
    assert wd.thai_date(None) == "ไม่มีข้อมูล"


def test_parse_helpers_accept_what_postgrest_returns():
    assert wd.parse_date("2026-11-06") == date(2026, 11, 6)
    assert wd.parse_date("2026-11-08T01:00:00.247453+00:00") == date(2026, 11, 8)
    assert wd.parse_date(date(2026, 11, 6)) == date(2026, 11, 6)
    assert wd.parse_date(None) is None
    assert wd.parse_dt("2026-11-08T01:00:00Z") == datetime(
        2026, 11, 8, 1, 0, tzinfo=timezone.utc
    )


# --------------------------------------------------------------------------
# notify.py
# --------------------------------------------------------------------------


def test_truncate_keeps_short_messages_untouched():
    assert notify.truncate("สั้น") == "สั้น"


def test_truncate_cuts_long_messages_below_the_telegram_limit():
    out = notify.truncate("x" * 5000)
    assert len(out) <= notify.MAX_MESSAGE_CHARS
    assert out.endswith("(ตัดข้อความ)")


def test_send_without_credentials_raises_rather_than_failing_silently(monkeypatch):
    monkeypatch.delenv("TELEGRAM_BOT_TOKEN", raising=False)
    monkeypatch.delenv("TELEGRAM_CHAT_ID", raising=False)
    with pytest.raises(notify.NotifyError):
        notify.send("hello")


# --------------------------------------------------------------------------
# 8. the day's prices actually all arrived (round B1)
#
# The gap this closes: on 2026-11-10 only 54 of 93 funds had prices, every
# existing check stayed green because 15/24 = 62.5% is internally consistent,
# and the sheet built from it looked perfectly ordinary.
# --------------------------------------------------------------------------


def test_complete_coverage_says_nothing():
    assert wd.check_coverage(coverage_row(93, 93, True), AS_OF) == []


def test_incomplete_coverage_is_an_alert():
    findings = wd.check_coverage(coverage_row(54, 93, False), AS_OF)
    assert [f.level for f in findings] == [wd.ALERT]
    assert findings[0].code == "coverage_incomplete"


def test_the_alert_carries_the_numbers_not_just_a_verdict():
    """"ข้อมูลไม่ครบ" on its own cannot be acted on. 54 of 93 can."""
    text = wd.check_coverage(coverage_row(54, 93, False), AS_OF)[0].text
    assert "54" in text and "93" in text
    assert thai_day(AS_OF) in text


def test_a_single_missing_fund_is_tolerated():
    """92/93 = 98.9%: funds do occasionally report late one at a time, and an
    alert every time one does is an alert nobody reads."""
    assert wd.check_coverage(coverage_row(92, 93, True), AS_OF) == []


def test_missing_coverage_data_is_not_an_alarm():
    """If the RPC gave nothing back, say nothing rather than cry wolf."""
    assert wd.check_coverage(None, AS_OF) == []
    assert wd.check_coverage({}, AS_OF) == []


def test_incomplete_prices_report_one_cause_not_two():
    """A missing sheet on a day with incomplete prices is the gate doing its
    job. Reporting both would train the reader to skim past the pair."""
    snap = healthy_snapshot()
    snap.coverage = coverage_row(54, 93, False)
    snap.facts_max = AS_OF - timedelta(days=1)
    findings = wd.build_findings(snap, TODAY, NOW)
    codes = [f.code for f in findings]
    assert codes == ["coverage_incomplete"]


def test_a_missing_sheet_on_a_complete_day_is_still_reported():
    """The suppression above must not swallow the original check."""
    snap = healthy_snapshot()
    snap.facts_max = AS_OF - timedelta(days=1)
    codes = [f.code for f in wd.build_findings(snap, TODAY, NOW)]
    assert "facts_behind" in codes


def test_heartbeat_shows_the_count_every_day():
    """A universe sliding from 93 to 88 over a month trips no single-day
    threshold. Printing it daily is what makes that visible to a person."""
    snap = healthy_snapshot()
    message = wd.format_message(snap, wd.build_findings(snap, TODAY, NOW), NOW)
    assert "ราคา 93/93" in message


def test_heartbeat_without_coverage_does_not_invent_a_number():
    snap = healthy_snapshot()
    snap.coverage = None
    message = wd.format_message(snap, wd.build_findings(snap, TODAY, NOW), NOW)
    assert "ราคา —" in message


# --------------------------------------------------------------------------
# 17 พ.ย. 2026 · สามจุดบอดที่เปิดพร้อมกันในวันเดียว
#
# เช้าวันนั้นข้อมูลราคาค้างอยู่ที่ศุกร์ 13 พ.ย. ขณะที่เป็นวันอังคารที่ 17 แล้ว
# check_data_arrival ใช้เกณฑ์ 5 วันเต็ม · อายุ 4 วัน · 4 >= 5 เป็นเท็จ เงียบ
# เกณฑ์นั้นไม่ได้ตั้งผิด มันต้องกว้างพอทนวันหยุดยาว (ศุกร์+ส+อา+จันทร์หยุด)
# ราคาที่จ่ายคือท่อตันวันอังคารจะรู้วันพุธ และตันวันศุกร์จะรู้หลังบทสรุปออก
# --------------------------------------------------------------------------

SAT = date(2026, 11, 7)
SUN = date(2026, 11, 8)


def test_last_saturday_is_today_when_today_is_saturday():
    assert wd.last_saturday(SAT) == SAT
    assert wd.last_saturday(SUN) == SAT
    assert wd.last_saturday(TODAY) == SAT          # จันทร์ 9
    assert wd.last_saturday(date(2026, 11, 13)) == SAT   # ศุกร์ 13


def test_a_week_with_no_published_brief_is_reported():
    snap = healthy_snapshot()
    snap.brief_last = {"publish_date": "2026-10-31", "status": "published"}
    codes = [f.code for f in wd.build_findings(snap, TODAY, NOW)]
    assert codes == ["brief_stale"]


def test_a_brief_published_for_the_finished_week_is_silent():
    snap = healthy_snapshot()
    snap.brief_last = {"publish_date": "2026-11-07", "status": "published"}
    assert wd.build_findings(snap, TODAY, NOW) == []


def test_saturday_itself_gets_the_day_to_finish():
    """คิวส่งงานช้า 7-8 ชม. เป็นปกติ · เตือนตอนเช้าวันเสาร์คือเตือนก่อนเวลา"""
    snap = healthy_snapshot()
    snap.brief_last = {"publish_date": "2026-10-31", "status": "published"}
    snap.membership_last = SAT
    sat_now = datetime(2026, 11, 7, 9, 0, tzinfo=timezone.utc)
    snap.fetch_last_at = datetime(2026, 11, 7, 4, 10, tzinfo=timezone.utc)
    assert [f.code for f in wd.build_findings(snap, SAT, sat_now)] == []


def test_never_having_published_a_brief_is_its_own_message():
    assert [f.code for f in wd.check_weekly_brief(None, TODAY)] == ["brief_missing"]


def test_a_missing_membership_snapshot_is_reported():
    assert [f.code for f in wd.check_membership_snapshot(None, TODAY)] == ["snapshot_missing"]


def test_one_missed_night_of_snapshots_is_tolerated_two_is_not():
    assert wd.check_membership_snapshot(TODAY - timedelta(days=1), TODAY) == []
    codes = [f.code for f in wd.check_membership_snapshot(TODAY - timedelta(days=2), TODAY)]
    assert codes == ["snapshot_stale"]


def test_a_late_queue_is_not_a_broken_pipeline():
    """เคสจริงของ 17 พ.ย. เวลา 10:30 UTC

    รอบล่าสุดเขียนเมื่อ 16 พ.ย. 12:24 UTC คือ 22.1 ชม. ก่อนหน้า ซึ่งอยู่ใน
    พิสัยปกติของคิว · ด่านต้องเงียบ ไม่งั้นมันจะดังเกือบทุกเช้าและถูกเลิกอ่าน
    """
    last = datetime(2026, 11, 16, 12, 24, tzinfo=timezone.utc)
    now = datetime(2026, 11, 17, 10, 30, tzinfo=timezone.utc)
    assert (now - last).total_seconds() / 3600 < wd.MAX_FETCH_GAP_HOURS
    assert wd.check_fetch_pulse(last, now) == []


def test_a_whole_cycle_missed_is_reported():
    last = datetime(2026, 11, 16, 12, 24, tzinfo=timezone.utc)
    now = datetime(2026, 11, 18, 9, 0, tzinfo=timezone.utc)   # 44.6 ชม.
    codes = [f.code for f in wd.check_fetch_pulse(last, now)]
    assert codes == ["fetch_gap"]


def test_no_fetch_log_at_all_is_reported():
    now = datetime(2026, 11, 18, 9, 0, tzinfo=timezone.utc)
    assert [f.code for f in wd.check_fetch_pulse(None, now)] == ["fetch_never"]


def test_the_new_gate_sees_what_the_five_day_rule_cannot():
    """ตัวพิสูจน์ว่าด่านใหม่มีเหตุผลที่จะมีอยู่

    สถานะเดียวกัน: ข้อมูลล่าสุดศุกร์ 13 · วันนี้พุธ 18 · ท่อตันมาสองรอบ
    ด่านเดิมที่นับเป็นวันยังไม่ถึงเกณฑ์ 5 · ด่านใหม่ที่นับเป็นชั่วโมงดังแล้ว
    """
    as_of = date(2026, 11, 13)
    today = date(2026, 11, 18)
    assert (today - as_of).days == 5
    # ขยับไปวันก่อนหน้าหนึ่งวัน ด่านเดิมยังเงียบสนิท
    assert wd.check_data_arrival(as_of, date(2026, 11, 17)) == []
    last = datetime(2026, 11, 16, 12, 24, tzinfo=timezone.utc)
    now = datetime(2026, 11, 18, 9, 0, tzinfo=timezone.utc)
    assert [f.code for f in wd.check_fetch_pulse(last, now)] == ["fetch_gap"]


def test_build_findings_passes_the_clock_through_to_the_pulse_gate():
    """ถ้ามีใครลืมส่ง now ด่านนี้จะตายเงียบ · เคสนี้คือตัวกัน"""
    snap = healthy_snapshot()
    snap.fetch_last_at = datetime(2026, 11, 7, 4, 0, tzinfo=timezone.utc)
    codes = [f.code for f in wd.build_findings(snap, TODAY, NOW)]
    assert "fetch_gap" in codes


# --------------------------------------------------------------------------
# รอบ 1b · ด่าน proconfig (กติกา §7.4.1) และบรรทัดสรุปของด่านท่อข้อมูล
# --------------------------------------------------------------------------


def test_function_settings_intact_is_silent():
    assert wd.check_function_settings(function_settings_rows()) == []


def test_lost_timeout_is_an_alert_that_names_the_function_and_the_fix():
    rows = function_settings_rows(**{
        "build_daily_facts(date,boolean)": ["search_path=public, pg_temp"],
    })
    findings = wd.check_function_settings(rows)
    assert [f.code for f in findings] == ["fn_settings_lost"]
    assert findings[0].level == wd.ALERT
    assert "build_daily_facts(date,boolean)" in findings[0].text
    assert "statement_timeout=60s" in findings[0].text
    assert "2026-11-18_function_timeout.sql" in findings[0].text


def test_create_or_replace_wipes_everything_and_both_values_are_named():
    # create or replace ล้างทั้งก้อน · proconfig กลายเป็นว่าง
    rows = function_settings_rows(**{"catch_up_daily_facts(integer)": []})
    findings = wd.check_function_settings(rows)
    assert len(findings) == 1
    assert "search_path=public, pg_temp" in findings[0].text
    assert "statement_timeout=60s" in findings[0].text


def test_a_function_that_disappeared_is_reported():
    rows = function_settings_rows(**{"build_daily_facts(date,boolean)": None})
    assert [f.code for f in wd.check_function_settings(rows)] == ["fn_missing"]


def test_both_functions_broken_gives_two_alerts():
    rows = function_settings_rows(**{
        "build_daily_facts(date,boolean)": [],
        "catch_up_daily_facts(integer)": [],
    })
    assert len(wd.check_function_settings(rows)) == 2


def test_unreadable_settings_is_an_alert_not_silence():
    findings = wd.check_function_settings(None)
    assert [f.code for f in findings] == ["fn_settings_unreadable"]
    assert findings[0].level == wd.ALERT


def test_an_empty_answer_is_not_the_same_as_unreadable():
    # [] = อ่านได้แต่ไม่มีฟังก์ชันเลย → ทั้งสองหาย ไม่ใช่ "อ่านไม่ได้"
    codes = [f.code for f in wd.check_function_settings([])]
    assert codes == ["fn_missing", "fn_missing"]


def test_build_findings_runs_the_settings_gate():
    snap = healthy_snapshot()
    snap.function_settings = None
    codes = [f.code for f in wd.build_findings(snap, TODAY, NOW)]
    assert "fn_settings_unreadable" in codes


def test_heartbeat_carries_the_pipeline_numbers_every_day():
    snap = healthy_snapshot()
    message = wd.format_message(snap, wd.build_findings(snap, TODAY, NOW), NOW)
    # NOW = 15:42 น. ไทย = 08:42 UTC · ดึงล่าสุด 04:30 UTC → 4.2 ชม.
    assert f"บทสรุป {thai_day(date(2026, 11, 7))}" in message
    assert f"สมาชิก {thai_day(TODAY)}" in message
    assert "ดึงล่าสุด 4 ชม.ก่อน" in message
    assert "timeout 2/2" in message
    assert "แผ่นตรงราคา 5/5" in message
    assert "\n" not in message          # Peat เคาะ 25 ธ.ค.: ยังเป็นบรรทัดเดียว


def test_heartbeat_counts_a_broken_function_even_before_it_alerts():
    snap = healthy_snapshot()
    snap.function_settings = function_settings_rows(**{"catch_up_daily_facts(integer)": []})
    assert "timeout 1/2" in wd.pipeline_summary(snap, NOW)


def test_pipeline_summary_never_invents_a_number():
    snap = healthy_snapshot()
    snap.brief_last = None
    snap.membership_last = None
    snap.fetch_last_at = None
    snap.function_settings = None
    snap.facts_drift = None
    assert wd.pipeline_summary(snap, NOW) == (
        "บทสรุป — · สมาชิก — · ดึงล่าสุด — · timeout — · แผ่นตรงราคา —")


class _Result:
    def __init__(self, data):
        self.data = data


class _RpcOnly:
    """client ปลอมที่ตอบเฉพาะ rpc('function_settings') · อย่างอื่นไม่ถูกเรียกในเทสต์นี้"""

    def __init__(self, behaviour):
        self.behaviour = behaviour

    def rpc(self, name, params):
        assert name == "function_settings" and params == {}
        if isinstance(self.behaviour, Exception):
            raise self.behaviour
        return self

    def execute(self):
        return _Result(self.behaviour)


def test_read_function_settings_turns_an_rpc_error_into_unreadable_not_a_crash():
    assert wd.read_function_settings(_RpcOnly(RuntimeError("permission denied for function"))) is None


def test_read_function_settings_keeps_the_rows_when_the_rpc_answers():
    rows = function_settings_rows()
    assert wd.read_function_settings(_RpcOnly(rows)) == rows


def test_read_function_settings_treats_a_null_body_as_an_empty_list():
    assert wd.read_function_settings(_RpcOnly(None)) == []


# --------------------------------------------------------------------------
# facts_drift — ตาข่ายจับแผ่น fact ที่ผิด (รอบ N1 · 25 ธ.ค. 2026)
# --------------------------------------------------------------------------

def test_facts_drift_quiet_when_every_sheet_matches_the_prices():
    assert wd.check_facts_drift(facts_drift_rows()) == []


def test_facts_drift_alerts_on_a_sheet_built_from_unsettled_prices():
    # ตัวเลขจริงของแผ่น 11 ธ.ค. 2026: 74 จาก 93 กองต่างเกิน 0.05 จุด
    findings = wd.check_facts_drift(facts_drift_rows(**{"2026-11-05": 74}))
    assert [f.code for f in findings] == ["facts_drift"]
    assert findings[0].level == wd.ALERT
    text = findings[0].text
    assert "ต่าง 74/93 กอง" in text
    assert thai_day(date(2026, 11, 5)) in text
    assert "VNQ ในแผ่น -1.23% ราคาจริง -1.84%" in text


def test_facts_drift_threshold_is_three_tickers_not_one():
    # IEF วันขึ้น XD คลาดได้ทีละกอง — ไม่ใช่แผ่นที่ผิด
    assert wd.check_facts_drift(facts_drift_rows(**{"2026-11-02": 2})) == []
    assert [f.code for f in wd.check_facts_drift(facts_drift_rows(**{"2026-11-02": 3}))] == ["facts_drift"]


def test_facts_drift_lists_every_bad_sheet_in_one_alert_oldest_first():
    findings = wd.check_facts_drift(facts_drift_rows(**{"2026-11-06": 17, "2026-11-03": 85}))
    assert len(findings) == 1
    text = findings[0].text
    assert text.index(thai_day(date(2026, 11, 3))) < text.index(thai_day(date(2026, 11, 6)))
    assert "17/93" in text and "85/93" in text


def test_facts_drift_unreadable_is_an_alert_not_silence():
    findings = wd.check_facts_drift(None)
    assert [f.code for f in findings] == ["facts_drift_unreadable"]
    assert findings[0].level == wd.ALERT


def test_facts_drift_is_wired_into_the_daily_findings():
    snap = healthy_snapshot()
    snap.facts_drift = facts_drift_rows(**{"2026-11-05": 74})
    assert "facts_drift" in [f.code for f in wd.build_findings(snap, TODAY, NOW)]


def test_heartbeat_counts_drifted_sheets():
    snap = healthy_snapshot()
    snap.facts_drift = facts_drift_rows(**{"2026-11-05": 74, "2026-11-04": 2})
    assert "แผ่นตรงราคา 4/5" in wd.pipeline_summary(snap, NOW)


class _DriftRpc:
    def __init__(self, behaviour):
        self.behaviour = behaviour
        self.calls = []

    def rpc(self, name, params):
        self.calls.append((name, params))
        if isinstance(self.behaviour, Exception):
            raise self.behaviour
        return self

    def execute(self):
        return _Result(self.behaviour)


def test_read_facts_drift_passes_the_thresholds_from_this_file():
    client = _DriftRpc(facts_drift_rows())
    assert wd.read_facts_drift(client) == facts_drift_rows()
    assert client.calls == [("facts_drift", {"p_sheets": 5, "p_tol_pp": 0.05})]


def test_read_facts_drift_turns_an_error_into_unreadable():
    assert wd.read_facts_drift(_DriftRpc(RuntimeError("function does not exist"))) is None


def test_read_facts_drift_null_body_is_an_empty_list():
    assert wd.read_facts_drift(_DriftRpc(None)) == []
