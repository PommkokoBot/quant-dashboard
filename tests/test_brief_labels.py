"""ป้ายไทยในบทสรุป: ครบทุกกอง เติมหลังผ่านด่าน และไม่ทำให้อะไรหาย"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "tests"))

import brief as brief_main  # noqa: E402
import brief_gates as bg  # noqa: E402
import brief_labels as bl  # noqa: E402
from test_brief_extremes import BAD, GOOD, _World  # noqa: E402

LABELS = bl.load_labels()


def _r(*sections):
    return {"sections": [{"heading": f"หัวข้อ {i}", "sentences": [{"text": t, "facts": ["x"]} for t in s]}
                         for i, s in enumerate(sections, 1)]}


def _texts(response):
    return [[s["text"] for s in sec["sentences"]] for sec in response["sections"]]


def test_every_label_is_distinct_and_clean():
    assert len(LABELS) == 103 and len(set(LABELS.values())) == 103
    for t, label in LABELS.items():
        assert re.fullmatch(r"[A-Z]{2,5}", t) and label == label.strip() and label
        assert not any(w in label for w in bg.FORBIDDEN_TH + bg.VAGUE_TIME_TH + bg.RAW_CODES), (t, label)


def test_the_new_funds_of_round_b_have_labels():
    sql = (ROOT / "sql/2026-12-26_round_b_new_funds.sql").read_text(encoding="utf-8")
    new = re.findall(r"^    \('([A-Z]+)', '[^']+', '(?:bond|currency|broad_market|thematic)'", sql, re.M)
    assert len(new) == 15 and set(new) <= set(LABELS)


def test_first_mention_in_each_section_gets_the_label():
    out = bl.annotate(_r(["GLD ขึ้น ส่วน SPY ลง", "GLD ยังนำ"], ["SPY กับ GLD"]), LABELS)
    assert _texts(out) == [["ทองคำ (GLD) ขึ้น ส่วน S&P 500 (SPY) ลง", "GLD ยังนำ"],
                           ["S&P 500 (SPY) กับ ทองคำ (GLD)"]]


@pytest.mark.parametrize("text", ["อยู่เหนือ SMA200", "S&P 500", "SPYG ไม่ใช่กองเรา", "XSPY", "DIAMOND", "Low Beta"])
def test_other_words_are_left_alone(text):
    assert _texts(bl.annotate(_r([text]), LABELS)) == [[text]]


def test_a_ticker_touching_thai_text_is_still_found():
    assert _texts(bl.annotate(_r(["กองGLDขึ้น"]), LABELS)) == [["กองทองคำ (GLD)ขึ้น"]]


def test_a_name_the_model_already_wrote_is_not_doubled():
    assert _texts(bl.annotate(_r(["ทองคำ (GLD) ขึ้น GLD ยังนำ"]), LABELS)) == [["ทองคำ (GLD) ขึ้น GLD ยังนำ"]]


def test_a_label_is_never_labelled_again():
    # ป้ายที่มีคำอังกฤษอยู่ในตัว ต้องไม่ถูกมองเป็นชื่อย่อของกองอื่น
    out = bl.annotate(_r(["AAA และ BBB"]), {"AAA": "กอง BBB เดิม", "BBB": "บี"})
    assert _texts(out) == [["กอง BBB เดิม (AAA) และ บี (BBB)"]]


def test_the_checked_text_is_kept_and_the_input_is_untouched():
    src = _r(["GLD ขึ้น", "ไม่มีชื่อกอง"])
    before = json.dumps(src)
    s = bl.annotate(src, LABELS)["sections"][0]["sentences"]
    assert s[0]["raw"] == "GLD ขึ้น" and s[0]["facts"] == ["x"] and "raw" not in s[1]
    assert json.dumps(src) == before


def test_a_fund_without_a_label_keeps_its_ticker():
    assert _texts(bl.annotate(_r(["ZZZ กับ GLD"]), LABELS)) == [["ZZZ กับ ทองคำ (GLD)"]]


def test_main_publishes_labels_after_the_gates(monkeypatch, capsys):
    w = _World(monkeypatch, [GOOD], labels={k: v for k, v in LABELS.items() if k != "SPY"})
    assert brief_main.main() == 0
    s = w.rows[0]["body_json"]["sections"][0]["sentences"][0]
    assert s["text"].startswith("สินค้าโภคภัณฑ์รวม (DBC)") and s["raw"] == GOOD["sections"][0]["sentences"][0]["text"]
    assert "สินค้าโภคภัณฑ์รวม (DBC)" in w.rows[0]["body_th"] and "สินค้าโภคภัณฑ์รวม (DBC)" in w.sent[0]
    assert "HACK" in capsys.readouterr().out      # กองที่ไม่มีป้ายต้องถูกบอกใน log


def test_held_drafts_show_what_the_gates_saw(monkeypatch):
    w = _World(monkeypatch, [BAD, BAD, BAD], labels=LABELS)
    assert brief_main.main() == 0
    assert w.rows[0]["status"] == "held" and "สินค้าโภคภัณฑ์รวม" not in w.rows[0]["body_th"]


def test_a_broken_label_file_does_not_stop_the_brief(monkeypatch, tmp_path):
    bad = tmp_path / "x.json"
    bad.write_text("{", encoding="utf-8")
    real = bl.load_labels
    w = _World(monkeypatch, [GOOD])
    monkeypatch.setattr(bl, "load_labels", lambda: real(bad))
    assert brief_main.main() == 0
    assert w.rows[0]["status"] == "published" and w.rows[0]["body_json"] == GOOD


def test_long_briefs_are_split_between_sections_not_cut():
    text = "\n\n".join(f"หัวข้อ {i}\n" + "ก" * 900 for i in range(7))
    parts = brief_main.message_parts(text)
    assert len(parts) == 2 and all(len(p) <= 4000 for p in parts) and "\n\n".join(parts) == text
    assert brief_main.message_parts("สั้น\n\nมาก") == ["สั้น\n\nมาก"]
