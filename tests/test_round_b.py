"""รอบ B: กองใหม่ได้ประวัติเต็มในรอบดึงปกติ และบทสรุปบอกว่า Breadth ไม่นับอะไร"""
from __future__ import annotations

import copy
import json
import sys
from pathlib import Path

import pandas as pd
import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

import brief_facts as bf  # noqa: E402
import fetch_prices as fp  # noqa: E402

SHEET = json.loads((ROOT / "tests/fixtures/daily_facts_2026-11-13_v2.json").read_text(encoding="utf-8"))["sheet"]


def _df(days, price=100.0):
    idx = pd.to_datetime(days)
    return pd.DataFrame({c: [price] * len(days) for c in ("Open", "High", "Low", "Close", "Adj Close")}
                        | {"Volume": [100] * len(days)}, index=idx)


SHORT = _df(["2026-12-23", "2026-12-24"])
FULL = _df(["2010-01-04", "2010-01-05", "2026-12-23", "2026-12-24"])


def _run(monkeypatch, stored, last_close=100.0, full_history=False):
    asked, written, notes = [], [], []

    def fetch(ticker, start, full, now=None):
        asked.append(full)
        return FULL if full else SHORT
    monkeypatch.setattr(fp, "get_client", lambda: object())
    monkeypatch.setattr(fp, "get_active_instruments", lambda c: [{"id": 7, "ticker": "TLT"}])
    monkeypatch.setattr(fp, "fetch_yf_history", fetch)
    monkeypatch.setattr(fp, "get_stored_rows", lambda c, i, s: stored)
    monkeypatch.setattr(fp, "get_last_close", lambda c, i: ("2020-01-01", last_close))
    monkeypatch.setattr(fp, "upsert_ohlcv", lambda c, rows: written.extend(rows))
    monkeypatch.setattr(fp, "log_fetch", lambda c, i, status, msg=None, detail=None: notes.append(status))
    fp.run(10, full_history, "TLT")
    return asked, [r["date"] for r in written], notes


def test_a_fund_with_no_prices_gets_its_whole_history(monkeypatch):
    asked, dates, _ = _run(monkeypatch, stored={})
    assert asked == [False, True] and dates[0] == "2010-01-04" and len(dates) == 4


def test_a_fund_already_on_file_is_not_pulled_again(monkeypatch):
    stored = {"2026-12-23": (100.0, 100.0)}
    asked, dates, _ = _run(monkeypatch, stored)
    assert asked == [False] and dates == ["2026-12-23", "2026-12-24"]


def test_a_reactivated_fund_is_not_compared_with_its_old_last_close(monkeypatch):
    # ราคาสุดท้ายก่อนปิดใช้ห่างจากแท่งแรกของประวัติเต็มมาก ถ้าเอามาเทียบจะขึ้นธงปลอม
    _, _, notes = _run(monkeypatch, stored={}, last_close=10.0)
    assert notes == ["ok"]


def _breadth_labels(counted, tracked):
    s = copy.deepcopy(SHEET)
    s["meta"]["universe_n"] = tracked
    for when in ("today", "prior_21d"):
        s["groups"]["breadth"][when]["universe"] = counted
    return [f.label for f in bf.select_facts(s).facts if f.id.startswith("breadth.")]


def test_breadth_labels_say_what_is_left_out():
    labels = _breadth_labels(95, 103)
    assert len(labels) == 6 and all("ไม่รวมพันธบัตรและค่าเงิน" in x for x in labels)


def test_sheets_from_before_round_b_keep_their_old_labels():
    assert not any("ไม่รวม" in x for x in _breadth_labels(93, 93))
    assert not any("ไม่รวม" in f.label for f in bf.select_facts(SHEET).facts)
