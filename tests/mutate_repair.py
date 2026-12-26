#!/usr/bin/env python3
"""พิสูจน์ว่าเทสต์ของด่าน 6 กับการส่งร่างกลับไปแก้ (tests/test_brief_extremes.py) แดงได้

ใช้ตัวขับของ tests/mutate_brief.py · ต่างกันแค่รายการจุดที่ทุบ

Run:  python tests/mutate_repair.py
"""
from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import mutate_brief as mb  # noqa: E402

G, B, P = "scripts/brief_gates.py", "scripts/brief.py", "scripts/brief_prompt.py"

# (id, ไฟล์, ทุบอะไร, ของเดิม, ของที่เอาไปแทน, ถ้าหลุดจะเกิดอะไร)
REPAIR_MUTATIONS = [
    ("E1", G, "false extreme never reported", "            if abs(best.value - fact.value) > 1e-9:",
     "            if False:", "the DBC mistake of 25 Dec 2026 is published a third time"),
    ("E2", G, "direction after a down word ignored",
     "        down = any(before.endswith(w) for w in DOWN_BEFORE)", "        down = False",
     "'ลดลงมากที่สุด' would be judged against the highest value"),
    ("E3", G, "bottom words treated as top", "            want_max = False\n        elif",
     "            want_max = True\n        elif", "'ต่ำสุด' would be judged upside down"),
    ("E4", G, "least words upside down", "            want_max = down\n", "            want_max = not down\n",
     "'ติดลบน้อยที่สุด' would be held although true"),
    ("E5", G, "unproven claims let through", "            if not peers or len(peers) < 2:\n                out.append(",
     "            if not peers or len(peers) < 2:\n                continue\n                out.append(",
     "a superlative with nothing behind it reaches the page"),
    ("E6", G, "clause break ignored", "    after = after[:min(cuts)] if cuts else after\n", "",
     "the number of another fund would be judged instead"),
    ("E7", G, "price levels not masked", '        masked = masked.replace(phrase, " " * len(phrase))',
     "        pass", "'จุดสูงสุด' would hold every brief"),
    ("E8", G, "asset class scope ignored", '    if "ประเภทสินทรัพย์" in text:', "    if False:",
     "true statements inside the asset class group would be held"),
    ("E9", G, "whole-list claim judged on part of the list", " or whole_list or other_scope:", " or other_scope:",
     "'ทั้งลิสต์' could be claimed from a handful of funds"),
    ("E10", G, "broad market bottom judged from the top five", "                return None   # ส่งให้โมเดลแค่ห้าอันดับบน",
     "                pass   # ส่งให้โมเดลแค่ห้าอันดับบน", "the fifth best market would pass as the worst"),
    ("E11", G, "sector or theme scope judged from other funds", " or whole_list or other_scope:", " or whole_list:",
     "a theme claim would be proven against unrelated funds"),
    ("E12", G, "21-day whole-list claim compared with the wrong peers",
     '        if whole_list:\n            return by_prefix("rank.all_")', '        if False:\n            return by_prefix("rank.all_")',
     "an asset class leader could be called the leader of all funds"),
    ("E13", G, "words that point back read forward", "    if _POINTS_BACK_RE.search(text[:start]) and not _OWN_NUMBER_RE.match(after):",
     "    if False:", "'-3.42% ซึ่งสูงที่สุด และ 1 วัน -0.27%' is true and would be held"),
    ("E14", G, "own number after the word ignored", " and not _OWN_NUMBER_RE.match(after):", ":",
     "'สูงสุดที่ +2.19%' would be judged by the number before it"),
    ("E15", G, "anything may stand between number and word", '    r"(?:ค่า|ระดับ|ผลตอบแทน)?(?:ที่)?',
     '    r"[^0-9]*(?:ที่)?', "another fund's superlative would be pinned on the number before it"),
    ("E16", G, "named fund ignored", "            fact = (_named_fact(text, start, end, cited, sel.universe)\n                    or _claimed_fact(text, start, end, cited))",
     "            fact = _claimed_fact(text, start, end, cited)", "'โดย IBIT ต่ำสุด' would be judged by the last number of the list before it"),
    ("E17", G, "position phrase ignored", "            if position is not None:\n                if position:", "            if False:\n                if position:",
     "'อันดับ 1 สูงสุดของทั้งลิสต์' copied from the sheet would be held"),
    ("E18", G, "wrong fund at that position accepted", "    if ticker != real.ticker:", "    if False:", "any fund could be called number one"),
    ("E19", G, "other metric proven by the 21-day ranking", "    return bool(_OTHER_METRIC_RE.search(before) or _OTHER_METRIC_RE.search(near))", "    return False",
     "a 13-week or volume claim would pass on a 21-day rank"),
    ("E20", G, "position claimed without its fact", "f.value == real.value for f in cited) else None", "f.value == real.value for f in cited) else \"\"",
     "the sentence would not need to cite the rank it claims"),
    ("E21", G, "position scope ignored", '    if "ทั้งลิสต์" not in after and "ทั้งหมด" not in after:', "    if False:",
     "first in US Sector would be proven by the whole-list ranking"),
    ("E22", G, "own number after the word overruled", "    if _numbers(after) and not _tickers_in(after[:m.start()] if m else after, universe):", "    if False:",
     "'HACK และ CIBR สูงสุดที่ +15.33% และ +10.28%' would be judged as CIBR"),
    ("R17", B, "sentence not kept", '"sentence": said.get(f.where, "")', '"sentence": ""',
     "nobody could tell a model mistake from a gate mistake"),
    ("R1", B, "no repair at all", "MAX_REPAIRS = 2", "MAX_REPAIRS = 0", "failed briefs wait a day again"),
    ("R2", B, "one repair too many", "MAX_REPAIRS = 2", "MAX_REPAIRS = 3", "the agreed limit is two"),
    ("R3", B, "gates not run again after a repair", "            left = check(fixed) if isinstance(fixed, dict) else []", "            left = []",
     "whatever the model sends back would be published"),
    ("R4", B, "repair error crashes the run", "        except Exception as exc:  # noqa: BLE001",
     "        except RuntimeError as exc:", "a busy model would lose the draft and its reasons"),
    ("R5", B, "empty repair accepted", '        if not isinstance(fixed, dict) or not fixed.get("sections"):',
     "        if False:", "an empty brief passes every gate and is published"),
    ("R6", G, "validate drops gate 6", "            + gate6_extremes(response, sel))", "            )",
     "gate 6 would exist, be tested, and never run on a real brief"),
    ("R7", B, "time guard ignored", "        if not may_start():", "        if False:",
     "the step could hit its 30 minute limit and write nothing"),
    ("R8", B, "time guard too late", "REPAIR_START_LIMIT_S = 12 * 60", "REPAIR_START_LIMIT_S = 25 * 60",
     "same, from a repair that starts too late"),
    ("R9", B, "repair walks the full budget", "                                 budget_s=REPAIR_BUDGET_S)",
     "                                 )", "two repairs could each walk the chain for minutes"),
    ("R10", B, "history not stored", '{**response, "repairs": history} if history else response', "response",
     "nobody could count which mistakes keep coming back"),
    ("R11", B, "message hides the repairs", "published_message(trade_date, body, len(history))",
     "published_message(trade_date, body)", "Peat could not tell a clean pass from a repaired one"),
    ("R12", B, "old model credited", "        response, model, findings = fixed, fixed_model, left",
     "        response, findings = fixed, left", "llm_model would name a model that did not write the text"),
    ("R13", P, "reasons left out of the repair request", "{f.where}: {f.detail}", "",
     "the model would be asked to fix it without being told what is wrong"),
    ("R14", P, "draft left out of the repair request", 'response.get("sections"', '{}.get("sections"',
     "the model would rewrite from scratch"),
    ("R15", B, "held message hides the repairs (published kept)",
     "        notify.send(held_message(trade_date, findings, len(history))",
     "        notify.send(held_message(trade_date, findings)", "Peat could not tell that two repairs already failed"),
    ("R16", B, "held message hides the repairs (stored held)",
     "            else held_message(trade_date, findings, len(history))",
     "            else held_message(trade_date, findings)", "same, when nothing was published before"),
]


if __name__ == "__main__":
    mb.MUTATIONS = REPAIR_MUTATIONS
    sys.exit(mb.main())
