#!/usr/bin/env python3
"""พิสูจน์ว่า tests/test_brief_labels.py แดงได้ · Run:  python tests/mutate_labels.py"""
from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import mutate_brief as mb  # noqa: E402

L, B = "scripts/brief_labels.py", "scripts/brief.py"
LABEL_MUTATIONS = [
    ("T1", L, "every mention labelled", "        if ticker in seen:", "        if False:",
     "each paragraph would repeat the same label over and over"),
    ("T2", L, "only the first section labelled", "        seen: set[str] = set()\n        sentences = []",
     "        seen = globals().setdefault('_S', set())\n        sentences = []", "readers who skip ahead meet bare tickers"),
    ("T3", L, "letters after a ticker ignored", "(?![A-Za-z0-9])", "", "SPYG would become a labelled SPY"),
    ("T4", L, "letters before a ticker ignored", "(?<![A-Za-z0-9&])", "", "XSPY would become a labelled SPY"),
    ("T5", L, "checked text thrown away", ', "raw": raw}', "}", "a published brief could not be checked again"),
    ("T11", L, "names in brackets doubled", '== "(" and', '== "~" and', "the reader would see S&P 500 (S&P 500 (SPY))"),
    ("T6", B, "labels never added", "        response = with_labels(response, sel.universe)", "        pass", "nothing would change for the reader"),
    ("T7", B, "held drafts labelled too", '    if status == "published":\n        response = with_labels', '    if True:\n        response = with_labels',
     "the held text would differ from what the gates judged"),
    ("T8", B, "broken label file crashes the run", "    except (OSError, ValueError) as exc:", "    except KeyError as exc:",
     "a typo in a json file would cost a whole weekly brief"),
    ("T9", B, "missing labels not reported", "    if missing:\n", "    if False:\n", "a new fund would stay unlabelled unnoticed"),
    ("T10", B, "long message cut again", "len(parts[-1]) + 2 + len(block) <= limit", "True", "Telegram would lose the last sections"),
]

if __name__ == "__main__":
    mb.MUTATIONS = LABEL_MUTATIONS
    sys.exit(mb.main())
