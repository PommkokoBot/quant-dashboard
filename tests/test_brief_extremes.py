"""ด่าน 6 (คำ "ที่สุด" ต้องเป็นที่สุดจริง) และการส่งร่างที่ตกด่านกลับไปแก้

ตัวเลขทั้งหมดเป็นของแผ่น 2026-12-11 · ประโยค DBC คัดจากบทสรุปที่เผยแพร่ไปจริง
25 ธ.ค. 2026 สองรอบติดกัน ซึ่งผ่านทุกด่านในตอนนั้น
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))

import brief as brief_main  # noqa: E402
import brief_gates as bg  # noqa: E402
import brief_prompt as bp  # noqa: E402
from brief_facts import Fact, Selection  # noqa: E402

W13 = {"IEF": 1.82, "VNQ": 0.93, "EFA": -7.74, "DBC": -13.36, "SPY": -7.49, "EEM": -15.54,
       "QQQ": -10.30, "IWM": -8.64}
D21 = {"IEF": 1.21, "VNQ": -2.23, "EFA": -5.94, "DBC": -6.84, "SPY": -7.18, "EEM": -7.64}
W1 = {"DBC": -3.46, "EFA": -3.07, "SPY": -3.13, "EEM": -3.09, "IEF": 0.94, "VNQ": -1.84, "IWM": -4.55}


def _sel() -> Selection:
    f = [Fact(f"retw.{t}.13w", f"{t} 13 สัปดาห์", v, "pct", ticker=t) for t, v in W13.items()]
    f += [Fact(f"retw.{t}.1w", f"{t} 1 สัปดาห์", v, "pct", ticker=t) for t, v in W1.items()]
    f += [Fact(f"ret.{t}.21d", f"{t} 21 วัน", v, "pct", ticker=t) for t, v in D21.items()]
    f += [Fact(f"rank.asset_class.{i}", f"{t} 21 วัน", v, "pct", ticker=t)
          for i, (t, v) in enumerate(sorted(D21.items(), key=lambda x: -x[1]), 1)]
    for code, rows in {
        "all_top": [("HACK", 15.33), ("CIBR", 10.28), ("UNG", 10.18)],
        "all_bottom": [("IBIT", -37.78), ("ETHA", -31.05), ("BLOK", -18.28)],
        "thematic_top": [("HACK", 15.33), ("CIBR", 10.28)],
        "thematic_bottom": [("IBIT", -37.78), ("ETHA", -31.05)],
        "broad_market": [("INDA", 3.33), ("IEF", 1.21), ("VNQ", -2.23), ("EWU", -3.14), ("EWY", -3.67)],
    }.items():
        f += [Fact(f"rank.{code}.{i}", f"{t} 21 วัน", v, "pct", ticker=t) for i, (t, v) in enumerate(rows, 1)]
    f += [Fact(f"rank.us_sector.{t}", f"{t} 21 วัน", v, "pct", ticker=t)
          for t, v in {"XLC": 2.19, "XLF": -7.37, "XLK": -10.49}.items()]
    for g, a21, a1 in (("low_beta", -3.42, -0.27), ("market_beta", -6.21, 0.36),
                       ("high_beta", -9.90, 0.71), ("negative_corr", -7.18, -3.32)):
        f += [Fact(f"beta.{g}.avg_21d", f"{g} 21 วัน", a21, "pct"), Fact(f"beta.{g}.avg_1d", f"{g} 1 วัน", a1, "pct")]
    f += [Fact(f"risk.{t}.atr_pctile_1y", f"{t} ATR", v, "pctile", ticker=t) for t, v in {"HACK": 97.62, "SPY": 93.25}.items()]
    f += [Fact("risk.SPY.pct_from_high", "SPY ห่างจุดสูงสุด", -9.77, "pct", ticker="SPY"),
          Fact("breadth.today.pct", "เหนือ SMA200", 25.81, "pct_level")]
    return Selection(facts=f, universe=set(W13) | {"HACK", "CIBR", "UNG", "IBIT", "ETHA", "BLOK", "XLC", "XLF", "XLK", "INDA"}, trade_date="2026-12-11")


def _resp(text, *facts):
    return {"sections": [{"heading": "ภาพรวม", "sentences": [{"text": text, "facts": list(facts)}]}]}


def _codes(text, *facts):
    return [f.code for f in bg.gate6_extremes(_resp(text, *facts), _sel())]


PUBLISHED_WRONG = [
    ("ส่วน DBC มีผลตอบแทนย้อนหลัง 13 สัปดาห์ลดลงมากที่สุดในกลุ่มหลักที่ -13.36% และมีผลตอบแทน 21 วันทำการล่าสุดที่ -6.84%",
     "retw.DBC.13w", "ret.DBC.21d"),
    ("ส่วน DBC มีผลตอบแทนย้อนหลัง 13 สัปดาห์ลดลงมากที่สุดในกลุ่มประเภทสินทรัพย์ที่ -13.36% โดยมีผลตอบแทน 1 สัปดาห์ที่ -3.46%",
     "retw.DBC.13w", "retw.DBC.1w"),
]


@pytest.mark.parametrize("case", PUBLISHED_WRONG)
def test_the_two_published_mistakes_are_caught_and_name_the_real_one(case):
    found = bg.validate(_resp(*case), _sel())
    assert [f.code for f in found] == ["false_extreme"]
    assert "EEM" in found[0].detail and "-15.54" in found[0].detail


@pytest.mark.parametrize("case", [
    ("EEM มีผลตอบแทน 13 สัปดาห์ย้อนหลังลดลงมากที่สุดในกลุ่มหลักที่ -15.54%", "retw.EEM.13w"),
    ("หากพิจารณาย้อนหลัง 13 สัปดาห์ EEM ติดลบสูงสุดที่ -15.54% ตามด้วย DBC ที่ -13.36%", "retw.EEM.13w", "retw.DBC.13w"),
    ("DBC ลดลงมากที่สุดในกลุ่มประเภทสินทรัพย์รอบ 1 สัปดาห์ที่ -3.46%", "retw.DBC.1w"),   # IWM -4.55 อยู่นอกกลุ่ม
    ("กลุ่ม Low Beta มีผลตอบแทนเฉลี่ยติดลบน้อยที่สุดที่ -3.42%", "beta.low_beta.avg_21d"),
    ("กลุ่ม High Beta มีค่าเฉลี่ย 21 วันลดลงต่ำสุดที่ -9.90% แม้ว่า 1 วันล่าสุดจะอยู่ที่ +0.71%", "beta.high_beta.avg_21d", "beta.high_beta.avg_1d"),
    ("กลุ่ม High Beta เพิ่มขึ้นมากที่สุดในรอบ 1 วันที่ +0.71%", "beta.high_beta.avg_1d"),
    ("ผลตอบแทน 21 วันสูงสุดของทั้งลิสต์ นำโดย HACK และ CIBR ที่ +15.33% และ +10.28% ตามลำดับ", "rank.all_top.1", "rank.all_top.2"),
    ("ในกลุ่ม US Sector XLC สูงสุดที่ +2.19% ขณะที่ XLK ต่ำที่สุดที่ -10.49%", "rank.us_sector.XLC", "rank.us_sector.XLK"),
    ("EEM ที่ -15.54% ลดลงมากที่สุดในรอบ 13 สัปดาห์ ขณะที่ IEF อยู่ที่ +1.82%", "retw.EEM.13w", "retw.IEF.13w"),
    ("EEM อยู่ที่ -15.54% ในรอบ 13 สัปดาห์ ลดลงมากที่สุดในกลุ่มหลัก ขณะที่ IEF อยู่ที่ +1.82%", "retw.EEM.13w", "retw.IEF.13w"),
    ("INDA สูงสุดในตลาดกว้างที่ +3.33%", "rank.broad_market.1"),
    # คำที่ชี้กลับไปหาตัวเลขข้างหน้า ขณะที่มีตัวเลขอื่นตามมา
    ("กลุ่ม Low Beta มีผลตอบแทนเฉลี่ย 21 วันอยู่ที่ -3.42% ซึ่งสูงที่สุด และเฉลี่ย 1 วันอยู่ที่ -0.27%", "beta.low_beta.avg_21d", "beta.low_beta.avg_1d"),
    ("กลุ่ม Low Beta เฉลี่ย 21 วันอยู่ที่ -3.42% ถือเป็นค่าที่สูงที่สุดในสี่กลุ่ม และเฉลี่ย 1 วันอยู่ที่ -0.27%", "beta.low_beta.avg_21d", "beta.low_beta.avg_1d"),
    ("EEM 13 สัปดาห์อยู่ที่ -15.54% ซึ่งลดลงมากที่สุด และ 1 สัปดาห์อยู่ที่ -3.09%", "retw.EEM.13w", "retw.EEM.1w"),
    # มีตัวเลขของตัวเองติดหลังคำ: ตัวนั้นชนะ
    ("กลุ่ม High Beta เฉลี่ย 21 วันอยู่ที่ -9.90% โดยเพิ่มขึ้นมากที่สุดที่ +0.71% ในรอบ 1 วัน", "beta.high_beta.avg_21d", "beta.high_beta.avg_1d"),
    ("XLF อยู่ที่ -7.37% สูงสุดที่ +2.19% คือ XLC", "rank.us_sector.XLF", "rank.us_sector.XLC"),
    # มีชื่อกองคั่น = คนละเรื่องกับตัวเลขข้างหน้า
    ("SPY 13 สัปดาห์อยู่ที่ -7.49% ซึ่ง EEM ลดลงมากที่สุดในกลุ่มหลักที่ -15.54%", "retw.SPY.13w", "retw.EEM.13w"),
])
def test_true_extremes_pass(case):
    assert _codes(*case) == []


@pytest.mark.parametrize("case", [
    ("CIBR มีผลตอบแทน 21 วันสูงสุดของทั้งลิสต์ที่ +10.28%", "rank.all_top.2"),
    ("XLF ต่ำสุดในกลุ่ม US Sector ที่ -7.37%", "rank.us_sector.XLF"),
    ("กลุ่ม Low Beta ติดลบมากที่สุดที่ -3.42%", "beta.low_beta.avg_21d"),
    ("IEF มีผลตอบแทน 21 วันสูงสุดของทั้งลิสต์ที่ +1.21%", "ret.IEF.21d"),
    ("กลุ่ม Market Beta เฉลี่ย 21 วันอยู่ที่ -6.21% ซึ่งสูงที่สุด และเฉลี่ย 1 วันอยู่ที่ +0.36%", "beta.market_beta.avg_21d", "beta.market_beta.avg_1d"),
    ("กลุ่ม High Beta เฉลี่ย 21 วันอยู่ที่ -9.90% ซึ่งสูงที่สุด และเฉลี่ย 1 วันอยู่ที่ +0.71%", "beta.high_beta.avg_21d", "beta.high_beta.avg_1d"),
    ("ผลตอบแทน 1 สัปดาห์ของ DBC ลดลงมากที่สุดที่ -3.46%", "retw.DBC.1w"),                 # ไม่บอกกลุ่ม IWM จึงนับ
])
def test_false_extremes_are_named(case):
    assert _codes(*case) == ["false_extreme"]


@pytest.mark.parametrize("case", [
    ("EEM ลดลงมากที่สุดของทั้งลิสต์ในรอบ 13 สัปดาห์ที่ -15.54%", "retw.EEM.13w"),          # แผ่นไม่มีครบทุกกอง
    ("EWY ต่ำสุดในตลาดกว้างที่ -3.67%", "rank.broad_market.5"),                           # ส่งแค่ห้าอันดับบน
    ("HACK มีความผันผวนสูงสุดในกลุ่มธีมที่เปอร์เซ็นไทล์ 98", "risk.HACK.atr_pctile_1y"),
    ("สัดส่วนกองเหนือ SMA200 ต่ำสุดที่ 25.81%", "breadth.today.pct"),
    ("EEM ลดลงมากที่สุด", "retw.EEM.13w"),                                               # ไม่มีตัวเลขให้ผูก
])
def test_what_cannot_be_proven_is_held(case):
    assert _codes(*case) == ["unproven_extreme"]


# --- 26 ธ.ค. 2026: รอบซ้อมป้ายไทย ด่าน 6 ตีตกประโยคจริงสามประโยค บทสรุปจึงใช้โควตาแก้หมดพอดี
TOP3 = ("rank.all_top.1", "rank.all_top.2", "rank.all_top.3")
LOW3 = ("rank.all_bottom.1", "rank.all_bottom.2", "rank.all_bottom.3")
LOW_LIST = "ท้ายแถวของทั้งลิสต์คือ IBIT, ETHA และ BLOK ที่ลดลง -37.78%, -31.05% และ -18.28% ตามลำดับ "


@pytest.mark.parametrize("case", [
    (LOW_LIST + "โดย IBIT มีผลตอบแทนต่ำสุดของทั้งลิสต์", *LOW3),
    (LOW_LIST + "โดย IBIT มีผลตอบแทน 21 วันต่ำสุดของทั้งลิสต์ และ ETHA อยู่ที่ -31.05%", *LOW3),
    ("HACK มาแรงเป็นอันดับ 1 สูงสุดของทั้งลิสต์และมีเปอร์เซ็นไทล์ของ ATR ที่ 97.62", "rank.all_top.1", "risk.HACK.atr_pctile_1y"),
    ("HACK มาแรงจากการเป็นอันดับ 1 สูงสุดของทั้งลิสต์ที่ +15.33% และมีเปอร์เซ็นไทล์ของ ATR ที่ 97.62", "rank.all_top.1", "risk.HACK.atr_pctile_1y"),
    ("SPY อยู่ที่ -7.18% ขณะที่อันดับ 1 สูงสุดของทั้งลิสต์คือ HACK ที่ +15.33%", "ret.SPY.21d", "rank.all_top.1"),
    ("ETHA เป็นอันดับ 2 ต่ำสุดของทั้งลิสต์ที่ -31.05%", "rank.all_bottom.2"),
])
def test_true_sentences_the_gate_used_to_reject(case):
    assert _codes(*case) == []


@pytest.mark.parametrize("case", [
    (LOW_LIST + "โดย ETHA มีผลตอบแทนต่ำสุดของทั้งลิสต์", *LOW3),
    ("CIBR มาแรงเป็นอันดับ 1 สูงสุดของทั้งลิสต์", "rank.all_top.1", "rank.all_top.2"),
    ("HACK เป็นอันดับ 1 ต่ำสุดของทั้งลิสต์ที่ +15.33%", "rank.all_top.1"),
    ("HACK เป็นอันดับ 2 สูงสุดของทั้งลิสต์ที่ +15.33%", "rank.all_top.1"),
    ("HACK อยู่หัวแถว ส่วน CIBR เป็นอันดับ 1 สูงสุดของทั้งลิสต์", *TOP3),
])
def test_the_same_shapes_with_the_wrong_fund_are_named(case):
    assert _codes(*case) == ["false_extreme"]


@pytest.mark.parametrize("case", [
    ("HACK เป็นอันดับ 1 สูงสุดในกลุ่ม US Sector ที่ +15.33%", "rank.all_top.1"),            # ผิดกลุ่ม
    ("HACK เป็นอันดับ 1 สูงสุดของทั้งลิสต์ในรอบ 13 สัปดาห์", "rank.all_top.1"),              # ผิดกรอบเวลา
    ("HACK เป็นอันดับ 1 สูงสุดของทั้งลิสต์ในรอบ 1 วัน", "rank.all_top.1"),
    ("HACK มี ATR เป็นอันดับ 1 สูงสุดของทั้งลิสต์", "rank.all_top.1"),                      # ผิดตัวชี้วัด
    ("HACK เป็นอันดับ 1 สูงสุดของทั้งลิสต์", "rank.all_top.2"),                             # ไม่ได้อ้าง fact
    ("ETHA มีเปอร์เซ็นไทล์ 97.62 โดย HACK มีผลตอบแทน 13 สัปดาห์ต่ำสุดของทั้งลิสต์", "risk.HACK.atr_pctile_1y"),
    # กองเดียวมีสองเลขในประโยค ไม่รู้ว่าหมายถึงตัวไหน และเลขท้ายเป็นของกองที่แผ่นไม่มีครบ
    ("EEM อยู่ที่ -15.54% และ -7.64% ส่วน HACK ATR ที่ 97.62 โดย EEM มีผลตอบแทนต่ำสุดของทั้งลิสต์",
     "retw.EEM.13w", "ret.EEM.21d", "risk.HACK.atr_pctile_1y"),
])
def test_shortcuts_prove_only_what_the_sheet_ranks(case):
    assert _codes(*case) == ["unproven_extreme"]


@pytest.mark.parametrize("text", [
    "SPY ห่างจากจุดสูงสุดของกรอบ 1 ปี -9.77%",
    "สิ่งที่ห่างจากปกติมากที่สุดคือความผันผวนของ HACK",
    "ส่วนต่างสูงสุดในรอบด้วยเปอร์เซ็นไทล์ที่ 99",
])
def test_phrases_that_do_not_compare_funds_are_left_alone(text):
    assert _codes(text, "risk.SPY.pct_from_high") == []


def test_prompt_tells_the_model_every_word_the_gate_judges():
    for w in bg.MOST_WORDS + bg.LEAST_WORDS + bg.BOTTOM_WORDS:
        assert w in bp.SYSTEM
    assert "ห้ามเทียบเองแล้วสรุปว่ากองไหนมากหรือน้อยที่สุด" in bp.SYSTEM


# --------------------------------------------------------------------------
# ส่งกลับไปแก้
# --------------------------------------------------------------------------

BAD = _resp(*PUBLISHED_WRONG[0])
GOOD = _resp("DBC มีผลตอบแทนย้อนหลัง 13 สัปดาห์ที่ -13.36%", "retw.DBC.13w")


def _check(r):
    return bg.validate(r, _sel())


def _run(answers, may_start=lambda: True, first=BAD):
    asked = []

    def redo(draft, why):
        asked.append((draft, [f.code for f in why]))
        a = answers[len(asked) - 1]
        if isinstance(a, Exception):
            raise a
        return a, f"m{len(asked)}"
    return brief_main.repair_until_clean(first, _check(first), "m0", redo, _check, may_start), asked


def test_a_clean_draft_is_never_sent_back():
    (resp, left, model, hist), asked = _run([], first=GOOD)
    assert (resp, left, model, hist, asked) == (GOOD, [], "m0", [], [])


def test_a_failed_draft_is_fixed_and_the_reason_is_kept():
    (resp, left, model, hist), asked = _run([GOOD])
    assert resp == GOOD and left == [] and model == "m1"
    assert asked == [(BAD, ["false_extreme"])]
    assert len(hist) == 1 and "EEM" in hist[0][0]["finding"]
    assert hist[0][0]["sentence"] == PUBLISHED_WRONG[0][0]      # ประโยคเดิม ไม่ใช่ประโยคที่แก้แล้ว


def test_every_gate_runs_again_on_the_fixed_draft():
    other = _resp("DBC อยู่ที่ -99.99%", "retw.DBC.13w")       # แก้จุดเดิมแต่เลขใหม่ไม่มีในแผ่น
    (resp, left, _, hist), asked = _run([other, GOOD])
    assert asked[1] == (other, ["unbacked_number"])
    assert resp == GOOD and left == [] and len(hist) == 2


def test_it_gives_up_after_the_limit_and_stays_held():
    (resp, left, _, hist), asked = _run([BAD, BAD, GOOD])
    assert brief_main.MAX_REPAIRS == 2 and len(asked) == 2 and len(hist) == 2
    assert left and resp == BAD


@pytest.mark.parametrize("answer", [
    brief_main.ModelUnavailable("503"), RuntimeError("HTTP 400"), ConnectionError("เน็ตหลุด"),
    json.JSONDecodeError("x", "y", 0), {}, {"sections": []}, {"sections": ["ไม่ใช่ dict"]}, None])
def test_a_repair_that_breaks_never_loses_the_draft(answer):
    (resp, left, model, hist), _ = _run([answer])
    assert resp == BAD and [f.code for f in left] == ["false_extreme"]
    assert model == "m0" and hist == []


def test_no_repair_starts_when_time_is_short():
    (_, left, _, _), asked = _run([GOOD], may_start=lambda: False)
    assert asked == [] and left


def test_the_worst_case_fits_the_step_timeout():
    worst = brief_main.REPAIR_START_LIMIT_S + brief_main.REPAIR_BUDGET_S + 3 * brief_main.READ_TIMEOUT_S
    assert worst <= 25 * 60      # เพดานสเตปคือ 30 นาที
    assert brief_main.REPAIR_BUDGET_S < brief_main.WALK_BUDGET_S


def test_the_repair_request_carries_facts_draft_and_reason():
    text = bp.build_repair("FACTS-HERE", {**BAD, "repairs": [["เก่า"]]}, _check(BAD))
    assert text.startswith("FACTS-HERE")
    assert "ลดลงมากที่สุดในกลุ่มหลัก" in text and "EEM 13 สัปดาห์ (-15.54)" in text
    assert "ภาพรวม ประโยคที่ 1" in text and "ทั้งฉบับ" in text and "repairs" not in text


class _World:
    def __init__(self, m, answers, prior=None, argv=(), labels=None):
        self.rows, self.sent, self.prompts, self.budgets = [], [], [], []
        it = iter(answers)

        def call(system, user, key, budget_s="default"):
            self.prompts.append(user)
            self.budgets.append(budget_s)
            a = next(it)
            if isinstance(a, Exception):
                raise a
            return json.dumps(a, ensure_ascii=False), "model-x"

        class Clock:
            @staticmethod
            def now(tz=None):
                return type("T", (), {"strftime": lambda s, f: "x"})()
        # ป้ายไทยมีชุดเทสต์ของตัวเอง (test_brief_labels.py) ที่นี่ปิดไว้เพื่อเทียบข้อความตรงตัว
        m.setattr(brief_main.bl, "load_labels", lambda: labels or {})
        m.setattr(sys, "argv", ["brief.py", *argv])
        m.setenv("GEMINI_API_KEY", "x")
        m.setattr(brief_main, "client", lambda: object())
        m.setattr(brief_main, "latest_trade_date", lambda sb: "2026-12-11")
        m.setattr(brief_main, "existing_brief", lambda sb, d: prior)
        m.setattr(brief_main, "ensure_sheet", lambda sb, d: ({}, ""))
        m.setattr(brief_main.bg, "gate0_sheet", lambda *a: [])
        m.setattr(brief_main.bf, "missing_groups", lambda s: [])
        m.setattr(brief_main.bf, "select_facts", lambda s: _sel())
        m.setattr(brief_main, "call_model", call)
        m.setattr(brief_main, "store", lambda sb, d, row, ex: self.rows.append(row))
        m.setattr(brief_main.notify, "send", self.sent.append)
        m.setattr(brief_main, "datetime", Clock)


def test_main_repairs_then_publishes_and_says_so(monkeypatch):
    w = _World(monkeypatch, [BAD, GOOD])
    assert brief_main.main() == 0
    row = w.rows[0]
    assert row["status"] == "published" and row["validation_log"] == []
    assert row["body_th"] == bg.to_text(GOOD)
    assert row["body_json"]["sections"] == GOOD["sections"]
    assert "EEM" in row["body_json"]["repairs"][0][0]["finding"]
    assert row["body_json"]["repairs"][0][0]["sentence"] == PUBLISHED_WRONG[0][0]
    assert "หลังแก้ 1 ครั้ง" in w.sent[0]
    assert "-15.54" in w.prompts[1] and w.budgets[1] == brief_main.REPAIR_BUDGET_S


def test_main_first_time_pass_is_unchanged(monkeypatch):
    w = _World(monkeypatch, [GOOD])
    assert brief_main.main() == 0
    assert w.rows[0]["body_json"] == GOOD and "หลังแก้" not in w.sent[0] and len(w.prompts) == 1


def test_main_still_failing_is_held_and_keeps_the_published_one(monkeypatch):
    w = _World(monkeypatch, [BAD, BAD, BAD], prior={"id": 7, "status": "published"}, argv=("--force",))
    assert brief_main.main() == 0
    assert w.rows == [] and "ไม่ถูกแตะ" in w.sent[0] and "EEM" in w.sent[0]
    assert "แม้ให้แก้แล้ว 2 ครั้ง" in w.sent[0]


def test_main_still_failing_with_nothing_published_is_stored_held(monkeypatch):
    w = _World(monkeypatch, [BAD, brief_main.ModelUnavailable("503")])
    assert brief_main.main() == 0
    assert w.rows[0]["status"] == "held" and w.rows[0]["validation_log"][0]["code"] == "false_extreme"
    assert "ให้แก้แล้ว" not in w.sent[0]


def test_main_two_failed_repairs_are_told_when_stored_held(monkeypatch):
    w = _World(monkeypatch, [BAD, BAD, BAD])
    assert brief_main.main() == 0
    assert w.rows[0]["status"] == "held" and len(w.rows[0]["body_json"]["repairs"]) == 2
    assert "แม้ให้แก้แล้ว 2 ครั้ง" in w.sent[0]


def test_no_write_repairs_too_but_writes_nothing(monkeypatch):
    w = _World(monkeypatch, [BAD, GOOD], argv=("--no-write",))
    assert brief_main.main() == 0
    assert len(w.prompts) == 2 and w.rows == [] and w.sent == []
