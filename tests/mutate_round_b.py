#!/usr/bin/env python3
"""พิสูจน์ว่า tests/test_round_b.py แดงได้ · Run:  python tests/mutate_round_b.py"""
from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import mutate_brief as mb  # noqa: E402

F, B = "scripts/fetch_prices.py", "scripts/brief_facts.py"
ROUND_B_MUTATIONS = [
    ("F1", F, "new fund keeps ten days", "                new_fund = not stored\n", "                new_fund = False\n",
     "15 new funds would have no SMA200 and no beta for a year"),
    ("F2", F, "every fund pulled in full every day", "                new_fund = not stored\n", "                new_fund = True\n",
     "the daily run would hammer Yahoo for the whole list"),
    ("F3", F, "old last close compared with 2010", "full_history or new_fund or basis is not None", "full_history or basis is not None",
     "a reactivated fund would log a false price jump"),
    ("L1", B, "exclusion not mentioned", 'scope = " ไม่รวมพันธบัตรและค่าเงิน" if', 'scope = "" if',
     "the brief would call 95 the whole list"),
    ("L2", B, "exclusion claimed for old sheets", "tracked and counted and counted < tracked", "True",
     "sheets that did count bonds would claim they did not"),
]

if __name__ == "__main__":
    mb.MUTATIONS = ROUND_B_MUTATIONS
    sys.exit(mb.main())
