#!/usr/bin/env python3
"""พิสูจน์ว่าเทสต์ของรอบ N1 (tests/test_n1_settle.py) แดงได้

ใช้ตัวขับของ tests/mutate_brief.py ทั้งชุด (คัดลอก scripts/tests/.github ไปที่ว่าง
รัน pytest ทั้งโฟลเดอร์ tests ด้วย -B แล้วทุบทีละจุด) · ต่างกันแค่รายการจุดที่ทุบ

Run:  python tests/mutate_n1.py
"""
from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import mutate_brief as mb  # noqa: E402

# (id, ไฟล์, ทุบอะไร, ของเดิม, ของที่เอาไปแทน, ถ้าหลุดจะเกิดอะไร)
N1_MUTATIONS = [
    ("N1", "scripts/fetch_prices.py", "close at 15:00",
     "SETTLE_CLOSE = dtime(16, 0)", "SETTLE_CLOSE = dtime(15, 0)",
     "the last hour of the session would be written as the close"),
    ("N2", "scripts/fetch_prices.py", "buffer 6 -> 0 hours",
     "SETTLE_BUFFER_HOURS = 6", "SETTLE_BUFFER_HOURS = 0",
     "the 15 Dec 2026 failure (fetched 3 h after the close, still wrong) is let through"),
    ("N3", "scripts/fetch_prices.py", "time zone ignored",
     'SETTLE_TZ = "America/New_York"', 'SETTLE_TZ = "UTC"',
     "every settle time off by 4-5 hours, and DST stops mattering"),
    ("N4", "scripts/fetch_prices.py", "unsettled rows kept",
     "    keep = [settle_time(_row_date(i)) <= now for i in df.index]",
     "    keep = [True for i in df.index]",
     "intraday prices are written as the close again"),
    ("N5", "scripts/fetch_prices.py", "boundary off by one (< instead of <=)",
     "    keep = [settle_time(_row_date(i)) <= now for i in df.index]",
     "    keep = [settle_time(_row_date(i)) < now for i in df.index]",
     "Python and SQL would disagree on the exact settle instant"),
    ("N6", "scripts/fetch_prices.py", "filter skipped inside fetch_yf_history",
     "            df, dropped = drop_unsettled(df, now or datetime.now(timezone.utc))",
     "            dropped = []",
     "ticker_change.py and every run write unsettled bars"),
    ("N7", "scripts/fetch_prices.py", "fetched_at not written",
     '                "fetched_at": stamp,\n', "",
     "every day stays unsettled forever and no sheet is ever built"),
    ("N8", "scripts/fetch_prices.py", "fetched_at ignores the given stamp",
     "    stamp = (fetched_at or datetime.now(timezone.utc)).isoformat()",
     "    stamp = datetime.now(timezone.utc).isoformat()",
     "rows could not be stamped with the download time"),
    ("N9", "scripts/brief.py", "unsettled refusal treated as a failure",
     'BY_DESIGN_PREFIXES = ("ข้อมูลไม่ครบ", "ยังไม่ถึงเวลา", "ราคายังไม่นิ่ง")',
     'BY_DESIGN_PREFIXES = ("ข้อมูลไม่ครบ", "ยังไม่ถึงเวลา")',
     "a late GitHub queue would turn the morning job red for the system working"),
    ("N10", "scripts/brief.py", "held overwrites published",
     '    return bool(prior) and prior.get("status") == "published" and status != "published"',
     "    return False",
     "a forced re-run that fails the gates would take the published brief off the page"),
    ("N11", "scripts/brief.py", "guard never consulted",
     "    if keeps_published(prior, status):", "    if False:",
     "the rule would exist and not be applied"),
    ("N12", "scripts/brief.py", "--trade-date ignored",
     "    trade_date = parse_trade_date_arg(args) or latest_trade_date(sb)",
     "    trade_date = latest_trade_date(sb)",
     "the 11 Dec re-run would silently rewrite the latest day instead"),
    ("N13", "scripts/brief.py", "bad --trade-date accepted",
     "        except ValueError:\n            sys.exit(f\"ERROR: --trade-date",
     "        except ValueError:\n            return None\n            sys.exit(f\"ERROR: --trade-date",
     "a typo would fall back to the latest day without a word"),
]


if __name__ == "__main__":
    mb.MUTATIONS = N1_MUTATIONS
    sys.exit(mb.main())
