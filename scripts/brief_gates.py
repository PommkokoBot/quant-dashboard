"""The gates a generated brief must pass before anything is published.

Every gate here is a pure function: a parsed model response and the day's facts
go in, a list of findings comes out. No network, no database, no clock. That is
deliberate and it is the one place this design differs from the usual pattern of
asking a second model to review the first -- a reviewer that can be wrong in the
same way as the thing it reviews is not a check, it is a second opinion.

The gates, in the order they run:

  0  the sheet carries every group the brief needs, for the day we asked for
  1  every number in a sentence matches a fact that sentence cites, in value
     AND in direction
  2  every ticker mentioned is one of the instruments the sheet covers
  3  no recommendation language, and no words that assume what day it is read
  4  every evaluative adjective is backed by a number the sentence cites
  5  every seasonal claim carries the baseline that makes it mean anything
  6  every "the most / the least" is really the most / the least of its peers

Failing any of them means the brief is not published (มติ ข้อ 3 ของรอบ B). The
findings are what gets written to validation_log and sent to Telegram, so each
one names the sentence and says what was wrong in words a person can act on.
"""
from __future__ import annotations

import re
from dataclasses import dataclass

from brief_facts import Selection

# ---------------------------------------------------------------------------
# Vocabulary. Kept at the top so changing policy never means reading the code.
# ---------------------------------------------------------------------------

# ข้อห้ามข้อแรกของโปรเจกต์: บอกสิ่งที่ข้อมูลแสดง ไม่ใช่สิ่งที่ควรทำ
FORBIDDEN_TH = [
    "ควรซื้อ", "ควรขาย", "ควรถือ", "น่าซื้อ", "น่าขาย", "น่าสะสม", "น่าลงทุน",
    "ทยอยสะสม", "ราคาเป้าหมาย", "เป้าหมายราคา", "แนะนำ", "ถูกเกินไป", "แพงเกินไป",

    # การไหลของเงิน: เรามีแต่ราคาและปริมาณหุ้นที่ซื้อขาย ไม่มีข้อมูลว่าเงิน
    # ไหลไปไหน ประโยคแบบ "เงินไหลเข้ากลุ่มปลอดภัย" จึงเป็นการแต่งเรื่อง
    # ที่ไม่มี fact ใดในแผ่นพิสูจน์ได้เลย (หลุดใน draft 14 พ.ย.)
    "ไหลเข้า", "ไหลออก", "เงินทุนไหล", "เม็ดเงิน", "กระแสเงิน", "พักเงิน",
    "หลบเข้า", "หลุมหลบภัย", "สินทรัพย์ปลอดภัย",

    # ป้ายชื่อกลุ่มที่เราไม่ได้คำนวณ: เราจัดกลุ่มด้วย beta กับสหสัมพันธ์
    # ไม่ได้จัดด้วยลักษณะธุรกิจ จะเรียก Defensive หรือ Cyclical ไม่ได้
    "ตั้งรับ", "เชิงรับ", "เชิงรุก", "วัฏจักร", "กลุ่มปลอดภัย",

    # ผู้เล่นที่เรามองไม่เห็น: แผ่นข้อมูลไม่รู้ว่าใครซื้อใครขาย
    "นักลงทุนสถาบัน", "รายย่อย", "ต่างชาติ", "กองทุนใหญ่", "ขาใหญ่",

    # คำขยายที่ฟังเหมือนมีหลักฐานแต่ไม่ผูกกับเกณฑ์ใด ใช้ตัวเลขพูดแทน
    "อย่างมีนัยสำคัญ", "อย่างมาก", "ชัดเจน",
]
FORBIDDEN_EN = [
    "buy", "sell", "accumulate", "undervalued", "overvalued",
    "overweight", "underweight", "recommend", "target price",

    # 7 ธ.ค. 2026: ตัวอย่างบทสรุปที่เขียนโดย LLM อีกตัวเดินผ่านด่านนี้ได้
    # ทั้งที่อ้างการไหลของเงินและแปะป้ายลักษณะธุรกิจ เพราะเขียนเป็นอังกฤษ
    # ฝั่งไทยห้ามไว้ครบแต่ฝั่งอังกฤษมีแค่คำสั่งซื้อขาย · ข้อห้ามเป็นเรื่อง
    # ของสิ่งที่เราไม่มีข้อมูล ไม่ใช่เรื่องของภาษาที่ใช้เขียน
    "defensive", "cyclical", "safe haven", "flight to quality",
    "risk-off", "risk off", "risk-on", "risk on",
    "inflow", "outflow", "fund flow", "money flow",
]

# บทสรุปถูกอ่านคนละวันกับวันที่ของข้อมูล และคิวของ GitHub ทำให้เวลาเผยแพร่
# ไม่แน่นอน คำเหล่านี้จึงกลายเป็นคำโกหกได้เองโดยไม่มีใครแก้อะไรเลย
# "สัปดาห์นี้" ไม่อยู่ในรายการนี้โดยตั้งใจ: มติ 17 บังคับให้บรีฟออกในสัปดาห์
# ISO เดียวกับวันข้อมูล คำนั้นจึงเป็นจริงตอนเผยแพร่ · แต่ "สัปดาห์ปัจจุบัน"
# ผิดแม้ตอนเผยแพร่ เพราะสัปดาห์นั้นปิดไปแล้วตอนตลาดปิดวันศุกร์
VAGUE_TIME_TH = ["วันนี้", "เมื่อวาน", "พรุ่งนี้", "ตอนนี้", "ขณะนี้", "เมื่อเช้า",
                 "สัปดาห์ปัจจุบัน"]

# ข้อ 11.5: คำประเมินทุกคำต้องผูกกับเกณฑ์ตัวเลขที่ตรวจด้วยเครื่องได้
EXTREME_WORDS = ["ผิดปกติ", "สูงผิดปกติ", "ต่ำผิดปกติ"]          # ต้องมี pctile >=95 หรือ <=5
SUPERLATIVE_WORDS = ["กว้างสุด", "แคบสุด", "สูงสุดในรอบ", "ต่ำสุดในรอบ"]  # ต้อง >=99 หรือ <=1
LEADER_WORDS = ["มาแรง"]                                          # ต้องอ้างอันดับต้น

# ขาดลอย = ส่วนต่างอยู่ปลายแถบ แต่ไม่ต้องถึงขั้น "ผิดปกติ"
WIDE_WORDS = ["ขาดลอย", "ทิ้งห่าง", "นำห่าง"]
# คำเรื่องปริมาณซื้อขาย ใช้ได้เพราะรอบ B2a เริ่มส่ง vol.week เข้า prompt
# (ก่อนหน้านี้ "มาเร็ว" อยู่ในรายการคำห้าม เพราะไม่มี fact ใดพิสูจน์ได้)
VOLUME_WORDS = ["มาเร็ว", "เร่งขึ้น", "คึกคัก", "ปริมาณหนาแน่น"]
# คำที่บอกว่าความกว้างของตลาดกำลังแย่ลง ต้องมีทั้งระดับและทิศทาง
FRAGILE_WORDS = ["เปราะบาง", "อ่อนแอลง", "ไม่ทั่วถึง"]
# คำที่บอกว่าของสองอย่างไปคนละทาง ต้องมีตัวเลขสองตัวที่เครื่องหมายต่างกันจริง
DIVERGE_WORDS = ["สวนทาง", "ขัดแย้งกัน", "ไปคนละทาง"]
# รอบ B2b-1: สองคำที่จองไว้ตั้งแต่ข้อ 11.5 แต่ไม่เคยมี fact รองรับ จนกลุ่ม risk
# ถูกส่งเข้า prompt · ก่อนรอบนี้ไม่มีด่านใดจับสองคำนี้เลย โมเดลจึงใช้ได้ฟรี
# แข็งแกร่ง = ราคาอยู่ช่วงบนของกรอบ 1 ปี · ขยายตัวชัด = ATR อยู่ปลายบนของกรอบ 1 ปี
STRONG_WORDS = ["แข็งแกร่ง"]
EXPAND_WORDS = ["ขยายตัวชัด"]

# รูปที่โมเดลเติมคำสร้อยท้ายคำอนุญาต · 6 ธ.ค. 2026 บทสรุปของ 4 ธ.ค. ถูกกัก
# ทั้งฉบับเพราะเขียน "ขยายตัวชัดเจน" ซึ่งคร่อม `ขยายตัวชัด` ที่อนุญาต (และมี
# ATR เปอร์เซ็นไทล์ 97.22 รองรับตามเกณฑ์) กับ `ชัดเจน` ที่ห้าม พร้อมกัน
# ⚠️ ขอบคำแบบ \b ใช้กับภาษาไทยไม่ได้เพราะไม่มีช่องว่างระหว่างคำ และถ้าปล่อย
# ให้ "ชัดเจน" ผ่านเมื่อมีอะไรนำหน้า "แนวโน้มชัดเจน" ก็จะผ่านไปด้วย ซึ่งผิด
# วิธีที่ใช้จึงเป็น "บัญชีอนุญาตมาก่อน": ตัดช่วงที่เป็นคำมีเงื่อนไขออกก่อน
# แล้วจึงไล่บัญชีคำห้ามกับส่วนที่เหลือ · เกณฑ์ของคำเหล่านี้ยังถูกบังคับอยู่
# ที่ด่าน 4 เหมือนเดิม ด่าน 3 ไม่ได้ปล่อยผ่านให้ใคร
#
# ⚠️ การตัด "ขยายตัวชัด" ครอบคำสร้อยทุกแบบอยู่แล้ว เพราะตัดฐานออกไปแล้ว
# เหลือ "เจน" ซึ่งไม่ตรงกับคำห้ามใด ไม่ต้องมีรายการรูปที่เติมคำสร้อยแยก
# (ลองใส่ไว้แล้วในรอบ 7 ธ.ค. 2026 · mutation พิสูจน์ว่ามันไม่ได้ทำงานเลย
#  ตัวทุบที่ลบรายการนั้นออกไม่ทำให้ชุดเทสต์แดง จึงถอดทั้งรายการและตัวทุบ)

# C1 (7 ธ.ค. 2026): คำเปรียบเทียบที่คู่ค่าของมันเท่ากัน ไม่ได้เปรียบเทียบอะไร
COMPARATIVE_WORDS = ["สูงกว่า", "ต่ำกว่า", "มากกว่า", "น้อยกว่า",
                     "ดีกว่า", "แย่กว่า", "เหนือกว่า", "ด้อยกว่า"]

# ด่าน 6 (25 ธ.ค. 2026): คำ "ที่สุด" เทียบกองกับกอง · บทสรุป 11 ธ.ค. เขียนสองรอบ
# ติดว่า DBC "ลดลงมากที่สุดในกลุ่มประเภทสินทรัพย์ที่ -13.36%" ทั้งที่ EEM -15.54%
# อยู่ในรายการเดียวกัน · ตัวเลขถูก ด่าน 1 จึงผ่าน และไม่มีด่านไหนถามว่า "ที่สุดจริงไหม"
MOST_WORDS = ["มากที่สุด", "มากสุด", "สูงที่สุด", "สูงสุด", "ดีที่สุด"]
LEAST_WORDS = ["น้อยที่สุด", "น้อยสุด"]
BOTTOM_WORDS = ["ต่ำที่สุด", "ต่ำสุด", "แย่ที่สุด"]
# "ลดลงมากที่สุด" = ค่าน้อยที่สุด · "ติดลบน้อยที่สุด" = ค่ามากที่สุด
DOWN_BEFORE = ["ลดลง", "ปรับลง", "ปรับตัวลง", "ติดลบ", "ลบ", "ร่วง", "ร่วงลง", "ขาดทุน", "ลง"]
# ช่วงที่มีคำ "ที่สุด" แต่ไม่ได้เทียบกองกับกอง
# - จุดสูงสุด/ต่ำสุด เป็นชื่อของระดับราคา · สูงสุดในรอบ มีเกณฑ์เปอร์เซ็นไทล์ในด่าน 4
# - "ห่างจากปกติมากที่สุด" คือประโยคเปิดที่ prompt ข้อ 18 สั่งให้เขียน
EXTREME_NOT_PEER = ["จุดสูงสุด", "จุดต่ำสุด", "สูงสุดในรอบ", "ต่ำสุดในรอบ",
                    "ห่างจากปกติมากที่สุด", "ต่างจากปกติมากที่สุด",
                    "ห่างจากค่าปกติมากที่สุด", "ต่างจากค่าปกติมากที่สุด"]
# คำขึ้นอนุประโยคใหม่: ตัวเลขหลังคำเหล่านี้เป็นของเรื่องอื่น
CLAUSE_BREAKS = ["ขณะที่", "ส่วน", "แต่", "ด้าน", "แม้"]

# B3: ตัวเลข breadth.* เป็นสัดส่วนในลิสต์ที่เราเลือกเอง ไม่ใช่ของตลาด
# กติกาข้อ 16 ของ prompt ห้ามตั้งประธานเป็น "ตลาด" มาตั้งแต่ v2.6 แต่ไม่มี
# ด่านบังคับ · ห้ามเฉพาะประโยคที่อ้าง breadth.* เพราะคำว่า "ตลาด" ยังถูกต้อง
# ที่อื่น เช่น "ตลาดเกิดใหม่" ซึ่งเป็นชื่อสินทรัพย์ของ EEM และ
# "วันที่ตลาดสหรัฐปิดทำการ" ซึ่งเป็นข้อเท็จจริงของปฏิทิน
MARKET_WORD = "ตลาด"

EXTREME_PCTILE = 95.0
SUPERLATIVE_PCTILE = 99.0
WIDE_PCTILE = 90.0
VOL_Z_MIN = 1.0          # ปริมาณซื้อขายสูงกว่าฐาน 1 ส่วนเบี่ยงเบน
VOL_RVOL_MIN = 1.5       # หรือ 1.5 เท่าของฐาน 20 สัปดาห์
BREADTH_WEAK_PCT = 50.0  # เกณฑ์ "ไม่ทั่วถึง": ต่ำกว่าครึ่ง และต่ำกว่า 21 วันก่อน
STRONG_POS_MIN = 80.0    # ตำแหน่งราคาในกรอบ 1 ปี (risk.*.pos_52w)
EXPAND_ATR_PCTILE = 90.0  # เปอร์เซ็นไทล์ของ ATR ในกรอบ 1 ปี (risk.*.atr_pctile_1y)

# รหัส fact และรหัสกลุ่มดิบ: เป็นชื่อภายในของเรา ไม่ใช่ภาษาที่คนอ่านรู้จัก
# 11 พ.ย. โมเดลเขียน "อันดับ 1 ของ all_top" ลงในบทสรุปที่ส่งถึงคนจริง
RAW_CODES = [
    "all_top", "all_bottom", "thematic_top", "thematic_bottom", "us_sector",
    "asset_class", "broad_market", "week_current", "week_next", "month_next",
    "low_beta", "high_beta", "market_beta", "negative_corr",
    "seasonal_baseline", "baseline_week", "baseline_month",
    "ret.day", "ret.week", "vol.week", "facts_version",
    "atr_pct", "pos_52w", "pct_from_high",   # atr_pct ครอบ atr_pctile_1y ด้วย
]
# ความยาวสูงสุดของทั้งบทสรุป: ยาวกว่านี้คือเขียนเกินตัวเลขที่มี
BODY_MAX_CHARS = 5000

# คำที่บอกทิศทางลง ใช้ตรวจว่าประโยคที่เขียนค่าสัมบูรณ์ของตัวเลขติดลบ
# ได้บอกทิศทางไว้จริง -- ตัวเลขถูกแต่ทิศผิดคือความผิดพลาดที่อันตรายที่สุด
NEGATIVE_WORDS = [
    "ติดลบ", "ลดลง", "ตามหลัง", "ต่ำกว่า", "แย่กว่า", "ร่วง", "ขาดทุน",
    "น้อยกว่า", "ถดถอย", "ลบ", "−", "-",
]

# ตัวพิมพ์ใหญ่ที่ไม่ใช่ ticker
# ISO เพิ่ม 16 พ.ย. 2026 หลังรอบ no-write ของจริงกักบทสรุปสองประโยค: ป้ายชื่อ
# fact ของเราเองเขียนว่า "หมายเลขสัปดาห์ ISO" โมเดลลอกคำนั้นไปเขียนในประโยค
# แล้วด่าน 2 อ่านว่าเป็นกองทุนที่ไม่มีในลิสต์ · เทสต์ test_no_fact_label_looks_
# like_an_unknown_ticker ไล่ทุกป้ายด้วยตัวจับเดียวกัน จะได้ไม่ต้องรอโมเดลพลาด
NON_TICKERS = {
    "CPI", "PCE", "GDP", "ETF", "AI", "US", "FOMC", "SMA", "ATR", "RVOL",
    "OPEX", "NFCI", "PDPA", "QQQ_SPY", "EPS", "PMI", "ISM", "PPI", "ISO",
}

# หน่วยเวลาที่ตามหลังตัวเลข: "21 วัน" คือคำบรรยายช่วง ไม่ใช่ค่าที่วัดได้
TIME_UNITS = ["วัน", "สัปดาห์", "เดือน", "ไตรมาส", "ปี"]
# ตัวเลขบรรยายที่ยอมให้ผ่านโดยไม่ต้องมี fact รองรับ ถ้าตามด้วยหน่วยเวลา
STRUCTURAL_MAX = 31

NUMBER_RE = re.compile(r"-?\d+(?:,\d{3})*(?:\.\d+)?")

# "อันดับ 1" names a position in a ranking, not a measurement. Left to gate 1's
# ordinary handling it is compared against the cited fact's value and always
# fails, which is what happened to the first brief a model ever produced here
# (11 พ.ย.). It is not simply skipped: the rank is in the fact's own id
# (rank.all_top.1), so the claim is checked against that instead -- a number
# the gate could not read before is now a number it verifies.
RANK_WORDS = ["อันดับ", "ลำดับ"]
RANK_RE = re.compile(r"(?:" + "|".join(RANK_WORDS) + r")\s*(?:ที่\s*)?(\d+)")
RANK_ID_RE = re.compile(r"\.(\d+)$")
TICKER_RE = re.compile(r"\b[A-Z]{2,6}\b")
ISO_DATE_RE = re.compile(r"\d{4}-\d{2}-\d{2}")
THAI_DATE_RE = re.compile(r"\d{1,2}\s*(?:ม\.ค\.|ก\.พ\.|มี\.ค\.|เม\.ย\.|พ\.ค\.|มิ\.ย\.|"
                          r"ก\.ค\.|ส\.ค\.|ก\.ย\.|ต\.ค\.|พ\.ย\.|ธ\.ค\.)")


@dataclass(frozen=True)
class Finding:
    gate: int
    code: str
    where: str      # which sentence, in words
    detail: str

    def line(self) -> str:
        return f"[ด่าน {self.gate}] {self.where}: {self.detail}"


# ---------------------------------------------------------------------------
# Gate 0 -- before a single token is sent to the model
# ---------------------------------------------------------------------------

def gate0_sheet(sheet: dict, want_trade_date: str, missing: list[str]) -> list[Finding]:
    """Refuse to generate at all when the inputs are not what we asked for.

    Catching this here rather than in the output is the point: a model handed an
    incomplete sheet does not fail, it writes around the hole. And a request we
    never send costs no quota.
    """
    out: list[Finding] = []
    if missing:
        out.append(Finding(0, "missing_groups", "แผ่นข้อมูล",
                           "ขาดกลุ่ม " + ", ".join(missing)))
    got = str((sheet.get("meta") or {}).get("trade_date", ""))
    if got != want_trade_date:
        out.append(Finding(0, "wrong_date", "แผ่นข้อมูล",
                           f"ขอวันที่ {want_trade_date} แต่แผ่นเป็นของ {got or '(ไม่มี)'}"))
    return out


# ---------------------------------------------------------------------------
# helpers shared by the output gates
# ---------------------------------------------------------------------------

def _strip_dates(text: str) -> str:
    """Dates carry digits that are not measurements."""
    return THAI_DATE_RE.sub(" ", ISO_DATE_RE.sub(" ", text))


def _numbers(text: str) -> list[tuple[float, str]]:
    """Every number worth checking, with the text that follows it.

    A small integer followed by a unit of time ("ในรอบ 21 วัน") describes a
    window rather than reporting a measurement, so it is left out. Anything
    else -- percentages, counts, spreads, percentiles -- has to come from a
    fact. 873 วัน is NOT skipped: it is above STRUCTURAL_MAX, so a wrong
    sample size still fails.
    """
    out = []
    cleaned = _strip_dates(text)
    rank_spans = [m.span(1) for m in RANK_RE.finditer(cleaned)]
    for m in NUMBER_RE.finditer(cleaned):
        # positions are checked by _rank_claims against the fact id instead
        if any(a <= m.start() < b for a, b in rank_spans):
            continue
        # Digits glued to the end of a word are part of the word, not a
        # measurement: SMA200, ATR14, S&P500. Without this the gate rejects
        # every sentence that names an indicator.
        if m.start() > 0 and cleaned[m.start() - 1].isascii() and cleaned[m.start() - 1].isalpha():
            continue
        raw = m.group().replace(",", "")
        try:
            val = float(raw)
        except ValueError:
            continue
        tail = cleaned[m.end():m.end() + 12].lstrip()
        if (abs(val) <= STRUCTURAL_MAX and float(val).is_integer()
                and any(tail.startswith(u) for u in TIME_UNITS)):
            continue
        out.append((val, tail))
    return out


def _rank_claims(text: str) -> list[int]:
    """Every position the sentence claims, as in 'อันดับ 1'."""
    return [int(m.group(1)) for m in RANK_RE.finditer(_strip_dates(text))]


def _ranks_offered(cited_ids) -> set[int]:
    """The positions the cited facts actually stand for.

    rank.all_top.1 is position 1. A fact id with no trailing number offers no
    position at all, so a sentence citing only those cannot claim one.
    """
    out = set()
    for fid in cited_ids:
        m = RANK_ID_RE.search(str(fid))
        if m and str(fid).startswith("rank."):
            out.add(int(m.group(1)))
    return out


def _implied_periods(cited_ids, index) -> list:
    """หมายเลขงวดของหน้าต่างฤดูกาลที่ประโยคอ้างอยู่แล้ว

    ประโยคที่อ้าง seasonal.week_current.win_pct ได้ผูกตัวเองกับหน้าต่าง
    week_current ไปแล้ว และหน้าต่างนั้นมีหมายเลขงวดค่าเดียวจากแผ่น (46) ·
    เลข 46 จึงถูกบ่งชี้ด้วยการอ้างนั้น ไม่ต่างจากที่ rank.all_top.1 บ่งชี้
    ว่าอันดับคือ 1 (ดู _ranks_offered ซึ่งเป็นกลไกเดียวกัน: ตัวระบุมาจาก
    "ประโยคอ้าง fact ตัวไหน" ไม่ใช่จาก "ประโยคเขียนเลขอะไร")

    ทำไมไม่ใช่การผ่อนด่าน: ค่าที่เพิ่มเข้ามาคือ period ของหน้าต่างที่ถูก
    อ้างเท่านั้น ไม่ใช่ค่าอื่นของหน้าต่างนั้น และไม่ใช่ period ของหน้าต่าง
    อื่น · เขียนเลขสัปดาห์ผิด (45) ยังถูกกัก · อ้างแต่สัปดาห์ที่ปิดแล้ว
    แล้วเขียนเลขของสัปดาห์ถัดไป (47) ก็ยังถูกกัก

    ที่มา: 15 พ.ย. 2026 รอบ no-write ที่สาม · B2a.2 ส่ง period เป็น fact
    แล้วแต่โมเดลอ้างเฉพาะ win_pct/mean_pct/n กับฐานเทียบ ด่าน 1 จึงยังกัก
    เลข 46 · การส่ง fact ให้พร้อมใช้ ไม่เท่ากับการที่โมเดลจะอ้างมัน
    """
    out = []
    seen = set()
    for fid in cited_ids:
        parts = str(fid).split(".")
        if len(parts) != 3 or parts[0] != "seasonal":
            continue
        sibling = f"seasonal.{parts[1]}.period"
        if sibling in seen:
            continue
        f = index.get(sibling)
        if f is not None and f.value is not None:
            seen.add(sibling)
            out.append(f)
    return out


def _matches(n: float, v: float) -> bool:
    """True when n is v written to the precision n uses.

    "0.9" matches 0.9164 and "6.25" matches 6.2491, because that is what
    rounding is. "6.5" matches neither.
    """
    s = f"{n:.10f}".rstrip("0")
    decimals = len(s.split(".")[1]) if "." in s else 0
    return abs(round(v, decimals) - n) < 1e-9


def _conditional_phrases() -> list[str]:
    """คำมีเงื่อนไขทุกคำ เรียงยาวไปสั้น เพื่อให้ตัดรูปที่ยาวกว่าออกก่อน"""
    words = (EXTREME_WORDS + SUPERLATIVE_WORDS + LEADER_WORDS + WIDE_WORDS
             + VOLUME_WORDS + FRAGILE_WORDS + DIVERGE_WORDS + STRONG_WORDS
             + EXPAND_WORDS)
    return sorted(set(words), key=len, reverse=True)


CONDITIONAL_PHRASES = _conditional_phrases()


def _mask_conditional(text: str) -> str:
    """ตัดช่วงที่เป็นคำมีเงื่อนไขออก ก่อนไล่บัญชีคำห้าม (ดู EXPAND_SUFFIXED)"""
    for w in CONDITIONAL_PHRASES:
        text = text.replace(w, " ")
    return text


def _sentences(response: dict):
    for si, section in enumerate(response.get("sections") or [], start=1):
        heading = str(section.get("heading", f"ส่วนที่ {si}"))
        for qi, sentence in enumerate(section.get("sentences") or [], start=1):
            yield f"{heading} ประโยคที่ {qi}", sentence


# ---------------------------------------------------------------------------
# Gate 1 -- numbers, and the direction they point
# ---------------------------------------------------------------------------

def gate1_numbers(response: dict, sel: Selection) -> list[Finding]:
    out: list[Finding] = []
    index = sel.by_id()

    for where, sentence in _sentences(response):
        text = str(sentence.get("text", ""))
        cited_ids = list(sentence.get("facts") or [])

        unknown = [fid for fid in cited_ids if fid not in index]
        for fid in unknown:
            out.append(Finding(1, "unknown_fact", where,
                               f"อ้าง fact id ที่ไม่มีในแผ่น: {fid}"))

        cited = [index[fid] for fid in cited_ids if fid in index]
        numeric = [f for f in cited if f.value is not None]
        # หมายเลขงวดที่หน้าต่างซึ่งประโยคอ้างบ่งชี้ไว้แล้ว (ดู _implied_periods)
        numeric += _implied_periods(cited_ids, index)

        offered = _ranks_offered(cited_ids)
        for pos in _rank_claims(text):
            if pos not in offered:
                out.append(Finding(
                    1, "unbacked_rank", where,
                    f"ประโยคอ้างอันดับที่ {pos} แต่ fact ที่อ้างไม่ได้เป็นอันดับนั้น "
                    f"({', '.join(str(f) for f in cited_ids) or 'ไม่ได้อ้างอะไรเลย'})"))

        for n, _tail in _numbers(text):
            hits = [f for f in numeric if _matches(abs(n) if n >= 0 else n, f.value)
                    or _matches(n, f.value)]
            if not hits:
                mag = [f for f in numeric if _matches(n, abs(f.value))]
                if not mag:
                    out.append(Finding(
                        1, "unbacked_number", where,
                        f"ตัวเลข {n:g} ไม่ตรงกับ fact ที่ประโยคนี้อ้าง "
                        f"({', '.join(fid for fid in cited_ids) or 'ไม่ได้อ้างอะไรเลย'})"))
                    continue
                hits = mag

            # the number was written as a magnitude of something negative
            if n > 0 and all(f.value < 0 for f in hits):
                if not any(w in text for w in NEGATIVE_WORDS):
                    out.append(Finding(
                        1, "wrong_direction", where,
                        f"ค่าจริงของ {hits[0].id} ติดลบ ({hits[0].value:g}) "
                        f"แต่ประโยคเขียน {n:g} โดยไม่มีคำบอกทิศทางลง"))
    return out


# ---------------------------------------------------------------------------
# Gate 2 -- tickers
# ---------------------------------------------------------------------------

def gate2_tickers(response: dict, sel: Selection) -> list[Finding]:
    out: list[Finding] = []
    for where, sentence in _sentences(response):
        text = str(sentence.get("text", ""))
        for token in TICKER_RE.findall(text):
            if token in NON_TICKERS or token in sel.universe:
                continue
            out.append(Finding(2, "unknown_ticker", where,
                               f"เอ่ยถึง {token} ซึ่งไม่อยู่ใน {len(sel.universe)} กองของวันนั้น"))
    return out


# ---------------------------------------------------------------------------
# Gate 3 -- language that is not ours to use
# ---------------------------------------------------------------------------

def gate3_language(response: dict) -> list[Finding]:
    out: list[Finding] = []
    for where, sentence in _sentences(response):
        text = str(sentence.get("text", ""))
        scan = _mask_conditional(text)
        low = text.lower()
        for w in FORBIDDEN_TH:
            if w in scan:
                out.append(Finding(3, "advice", where, f'ใช้คำว่า "{w}" ซึ่งเข้าข่ายคำแนะนำ'))
        for w in FORBIDDEN_EN:
            if re.search(r"\b" + re.escape(w) + r"\b", low):
                out.append(Finding(3, "advice", where, f'ใช้คำว่า "{w}" ซึ่งเข้าข่ายคำแนะนำ'))
        for w in VAGUE_TIME_TH:
            if w in text:
                out.append(Finding(3, "vague_time", where,
                                   f'ใช้คำว่า "{w}" ต้องระบุวันที่จริงแทน'))
        if MARKET_WORD in text and any(
                str(fid).startswith("breadth.") for fid in (sentence.get("facts") or [])):
            out.append(Finding(
                3, "market_subject", where,
                f'ประโยคที่อ้าง breadth.* ใช้คำว่า "{MARKET_WORD}" ไม่ได้ '
                "เพราะเป็นสัดส่วนในลิสต์ที่เราเลือกเอง "
                "ให้ใช้ประธานที่วัดได้จริง เช่น สัดส่วนกองที่อยู่เหนือ SMA200"))

        for code in RAW_CODES:
            if code in text:
                out.append(Finding(3, "raw_code", where,
                                   f'เขียนรหัสภายใน "{code}" ลงในประโยค '
                                   "ต้องใช้คำไทยที่คนอ่านเข้าใจ"))
    body = to_text(response)
    if len(body) > BODY_MAX_CHARS:
        out.append(Finding(3, "too_long", "ทั้งบทสรุป",
                           f"ยาว {len(body):,} ตัวอักษร เกินเพดาน "
                           f"{BODY_MAX_CHARS:,} ตัวอักษร"))
    return out


# ---------------------------------------------------------------------------
# Gate 4 -- adjectives have to be earned
# ---------------------------------------------------------------------------

def _section_pools(response: dict, index: dict) -> list[list]:
    """fact ที่ถูกอ้างในแต่ละหัวข้อ รวมทุกประโยคของหัวข้อนั้น

    มีไว้สำหรับคำขยายที่ต้องใช้สองค่าเทียบกัน (ดู FRAGILE_WORDS) · ร้อยแก้ว
    ธรรมชาติมักแยกการเปรียบเทียบเป็นสองประโยค ("ลดลงมาอยู่ที่ A · เทียบกับ
    21 วันก่อนที่ B") · 15 พ.ย. 2026 บรีฟเดียวกัน ข้อมูลเดียวกัน ผ่านเมื่อ
    โมเดลเขียนรวมประโยค ถูกกักเมื่อโมเดลแยกประโยค — ด่านที่คำตัดสินขึ้นกับ
    ตำแหน่งจุดฟูลสต็อปกำลังวัดสไตล์ ไม่ใช่ความจริง
    """
    pools = []
    for section in response.get("sections") or []:
        ids = set()
        for s in section.get("sentences") or []:
            ids.update(str(f) for f in (s.get("facts") or []) if str(f) in index)
        pools.append([index[f] for f in ids])
    return pools


def _sentences_by_section(response: dict):
    for si, section in enumerate(response.get("sections") or [], start=1):
        heading = str(section.get("heading", f"ส่วนที่ {si}"))
        for qi, sentence in enumerate(section.get("sentences") or [], start=1):
            yield si - 1, f"{heading} ประโยคที่ {qi}", sentence


def _value_in(facts, fid: str):
    return next((f.value for f in facts if f.id == fid), None)


def gate4_adjectives(response: dict, sel: Selection) -> list[Finding]:
    out: list[Finding] = []
    index = sel.by_id()
    pools = _section_pools(response, index)

    for si, where, sentence in _sentences_by_section(response):
        text = str(sentence.get("text", ""))
        cited = [index[f] for f in (sentence.get("facts") or []) if f in index]
        pool_facts = pools[si] if si < len(pools) else []
        pctiles = [f.value for f in cited if f.unit == "pctile" and f.value is not None]
        has_rank_top = any(f.id.startswith("rank.") and "_top" in f.id for f in cited)

        for w in EXTREME_WORDS:
            if w in text and not any(p >= EXTREME_PCTILE or p <= 100 - EXTREME_PCTILE
                                     for p in pctiles):
                out.append(Finding(
                    4, "unbacked_adjective", where,
                    f'ใช้คำว่า "{w}" แต่ไม่ได้อ้างเปอร์เซ็นไทล์ที่ถึงเกณฑ์ '
                    f"(ต้อง ≥{EXTREME_PCTILE:g} หรือ ≤{100 - EXTREME_PCTILE:g} · "
                    f"ที่อ้างมา: {pctiles or 'ไม่มี'})"))

        for w in SUPERLATIVE_WORDS:
            if w in text and not any(p >= SUPERLATIVE_PCTILE or p <= 100 - SUPERLATIVE_PCTILE
                                     for p in pctiles):
                out.append(Finding(
                    4, "unbacked_adjective", where,
                    f'ใช้คำว่า "{w}" ซึ่งเป็นการอ้างว่าสุดขั้ว ต้องมีเปอร์เซ็นไทล์ '
                    f"≥{SUPERLATIVE_PCTILE:g} หรือ ≤{100 - SUPERLATIVE_PCTILE:g} รองรับ "
                    f"(ที่อ้างมา: {pctiles or 'ไม่มี'})"))

        for w in LEADER_WORDS:
            if w in text and not has_rank_top:
                out.append(Finding(
                    4, "unbacked_adjective", where,
                    f'ใช้คำว่า "{w}" แต่ไม่ได้อ้าง fact อันดับต้น (rank.*_top.*)'))

        # ขาดลอย: ปลายแถบ แต่เกณฑ์ต่ำกว่า "ผิดปกติ"
        for w in WIDE_WORDS:
            if w in text and not any(p >= WIDE_PCTILE or p <= 100 - WIDE_PCTILE
                                     for p in pctiles):
                out.append(Finding(
                    4, "unbacked_adjective", where,
                    f'ใช้คำว่า "{w}" ต้องมีเปอร์เซ็นไทล์ ≥{WIDE_PCTILE:g} '
                    f"หรือ ≤{100 - WIDE_PCTILE:g} รองรับ "
                    f"(ที่อ้างมา: {pctiles or 'ไม่มี'})"))

        # ปริมาณซื้อขาย: ต้องอ้าง vol.week ของกองนั้นและต้องถึงเกณฑ์
        for w in VOLUME_WORDS:
            if w not in text:
                continue
            zs = [f.value for f in cited
                  if f.id.startswith("volw.") and f.id.endswith(".z")
                  and f.value is not None]
            rv = [f.value for f in cited
                  if f.id.startswith("volw.") and f.id.endswith(".rvol")
                  and f.value is not None]
            if not (any(z >= VOL_Z_MIN for z in zs)
                    or any(r >= VOL_RVOL_MIN for r in rv)):
                out.append(Finding(
                    4, "unbacked_adjective", where,
                    f'ใช้คำว่า "{w}" ต้องอ้างปริมาณซื้อขายรายสัปดาห์ที่ถึงเกณฑ์ '
                    f"(z ≥{VOL_Z_MIN:g} หรือ {VOL_RVOL_MIN:g} เท่าของฐาน · "
                    f"ที่อ้างมา z={zs or 'ไม่มี'} เท่า={rv or 'ไม่มี'})"))

        # ความกว้างของตลาดแย่ลง: ต้องมีทั้งระดับที่ต่ำกว่าครึ่ง และทิศทางที่ลง
        #
        # ผ่อนแบบมีเงื่อนไข (รอบ B2b-1.2 · 16 พ.ย. 2026)
        #
        # เดิมบังคับว่าค่าล่าสุดต้องอยู่ในรายการ fact ของประโยคเดียวกับคำขยาย
        # ด้วยเหตุผลว่า "คำนั้นกำลังตัดสินตัวเลขนั้น" (มติ 21) · รอบซ้อมบน
        # main คืน 16 พ.ย. โมเดลเขียนความจริงครบทั้งสองค่าแต่แยกสองประโยค
        # แล้วคำว่า "อ่อนแอลง" ไปตกอยู่ในประโยคของ "ค่าเทียบ":
        #   ป.1 "...อยู่ที่ 45.16% (42 จาก 93 กอง)"      → อ้าง breadth.today.*
        #   ป.2 "ซึ่งอ่อนแอลง เมื่อเทียบกับ 21 วันก่อน..." → อ้าง breadth.prior_21d.*
        # บทสรุปถูกกักทั้งที่ไม่มีอะไรผิด — เป็นบทเรียนเดียวกับ _section_pools
        # ("ด่านที่คำตัดสินขึ้นกับตำแหน่งจุดฟูลสต็อปกำลังวัดสไตล์") แต่สลับข้าง
        #
        # เงื่อนไขที่ยังเหลือไว้: ประโยคที่มีคำขยายต้องอ้าง fact ความกว้าง
        # อย่างน้อยหนึ่งตัว คำจึงยังเกาะอยู่กับเรื่องที่มันตัดสิน · ประโยคที่
        # พูดว่าอ่อนแอลงโดยไม่อ้างความกว้างเลย (เช่นพูดถึงกองทุนรายตัว) ยัง
        # ถูกกักเหมือนเดิม · ด่าน 1 ยังตรึงทุกตัวเลขกับประโยคของมันเอง
        for w in FRAGILE_WORDS:
            if w not in text:
                continue
            now = _value_in(cited, "breadth.today.pct")
            if now is None and any(f.id.startswith("breadth.") for f in cited):
                now = _value_in(pool_facts, "breadth.today.pct")
            was = _value_in(pool_facts, "breadth.prior_21d.pct")
            if now is None or was is None or not (now < BREADTH_WEAK_PCT and now < was):
                out.append(Finding(
                    4, "unbacked_adjective", where,
                    f'ใช้คำว่า "{w}" ต้องอ้าง fact ความกว้างของตลาดในประโยคนี้ '
                    f"และมีทั้งค่าล่าสุดกับค่า 21 วันก่อนอยู่ในหัวข้อเดียวกัน "
                    f"โดยล่าสุดต้องต่ำกว่า {BREADTH_WEAK_PCT:g}% "
                    f"และต่ำกว่าเดิม (ที่อ้างมา: ล่าสุด={now} เดิม={was})"))

        # แข็งแกร่ง: ต้องอ้างตำแหน่งราคาในกรอบ 1 ปีที่อยู่ช่วงบนจริง
        # ผูกกับ id ไม่ใช่กับหน่วย: breadth.today.pct ก็เป็น pct_level เหมือนกัน
        # และ 85% ของกองที่เหนือ SMA200 ไม่ได้พิสูจน์ว่ากองไหนแข็งแกร่ง
        for w in STRONG_WORDS:
            if w not in text:
                continue
            pos = [f.value for f in cited
                   if f.id.startswith("risk.") and f.id.endswith(".pos_52w")
                   and f.value is not None]
            if not any(p >= STRONG_POS_MIN for p in pos):
                out.append(Finding(
                    4, "unbacked_adjective", where,
                    f'ใช้คำว่า "{w}" ต้องอ้างตำแหน่งราคาในกรอบ 1 ปีที่ถึง '
                    f"{STRONG_POS_MIN:g} ขึ้นไป (ที่อ้างมา: {pos or 'ไม่มี'})"))

        # ขยายตัวชัด: ต้องอ้างเปอร์เซ็นไทล์ของ ATR ไม่ใช่เปอร์เซ็นไทล์อะไรก็ได้
        # (pair.*.pctile_3y ที่ 98 บอกเรื่องส่วนต่างของคู่ ไม่ได้บอกความผันผวน)
        for w in EXPAND_WORDS:
            if w not in text:
                continue
            atr = [f.value for f in cited
                   if f.id.startswith("risk.") and f.id.endswith(".atr_pctile_1y")
                   and f.value is not None]
            if not any(a >= EXPAND_ATR_PCTILE for a in atr):
                out.append(Finding(
                    4, "unbacked_adjective", where,
                    f'ใช้คำว่า "{w}" ต้องอ้างเปอร์เซ็นไทล์ของ ATR ในกรอบ 1 ปีที่ถึง '
                    f"{EXPAND_ATR_PCTILE:g} ขึ้นไป (ที่อ้างมา: {atr or 'ไม่มี'})"))

        # C1: คำเปรียบเทียบต้องมีอะไรที่ต่างกันจริงให้เปรียบ
        #
        # จัดกลุ่ม fact ที่ประโยคอ้างตามหน่วย แล้วถามว่ามีกลุ่มไหนที่ค่าต่างกัน
        # ไหม · ถ้ามี คำเปรียบเทียบมีที่ให้เกาะ ไม่ต้องกัก — กฎนี้สำคัญเพราะ
        # ประโยคฤดูกาลอ้างทั้งสัดส่วนปิดบวกและค่าเฉลี่ยในประโยคเดียว ของจริง
        # เมื่อ 4 ธ.ค. 2026 มีค่าเฉลี่ยเท่ากันพอดี (+0.29% ทั้งคู่) ขณะที่
        # สัดส่วนต่างกันจริง (80.00% กับ 58.90%) และคำว่า "สูงกว่า" เกาะกับ
        # สัดส่วน ประโยคนั้นจึงถูก ไม่ใช่ของที่ควรกัก
        if any(w in text for w in COMPARATIVE_WORDS):
            groups: dict[str, list[float]] = {}
            for f in cited:
                if f.value is not None and f.unit:
                    groups.setdefault(f.unit, []).append(f.value)
            pairs = {u: v for u, v in groups.items() if len(v) >= 2}
            if pairs and not any(len({round(x, 10) for x in v}) >= 2
                                 for v in pairs.values()):
                flat = sorted({round(x, 10) for v in pairs.values() for x in v})
                out.append(Finding(
                    4, "equal_values", where,
                    "ใช้คำเปรียบเทียบ แต่ค่าที่ประโยคนี้อ้างเท่ากันทุกคู่ "
                    f"({', '.join(f'{x:g}' for x in flat)}) "
                    "จึงไม่มีอะไรต่างกันให้เปรียบ — ให้เขียนว่าไม่ต่างจากค่าปกติ"))

        # สวนทาง: ต้องมีตัวเลขสองตัวที่เครื่องหมายต่างกันจริง
        for w in DIVERGE_WORDS:
            if w not in text:
                continue
            vals = [f.value for f in cited
                    if f.value is not None and f.unit in ("pct", "pct_points")]
            if not (any(v > 0 for v in vals) and any(v < 0 for v in vals)):
                out.append(Finding(
                    4, "unbacked_adjective", where,
                    f'ใช้คำว่า "{w}" ต้องอ้างตัวเลขสองตัวที่ทิศทางต่างกัน '
                    f"(ที่อ้างมา: {vals or 'ไม่มี'})"))
    return out


# ---------------------------------------------------------------------------
# Gate 5 -- a seasonal number without its baseline is not information
# ---------------------------------------------------------------------------

# "สัปดาห์ที่ 46 ปิดบวก 60% ของปีที่ผ่านมา" อ่านเหมือนบอกอะไร แต่ถ้าทุกสัปดาห์
# ปิดบวก 58.9% ประโยคนั้นแปลว่า "ปกติ" ไม่ใช่ "น่าสนใจ" · เกณฑ์นี้บังคับให้
# ตัวเลขฤดูกาลเดินมาคู่กับฐานเทียบของงวดเดียวกันเสมอ ไม่ใช่เรื่องสไตล์การเขียน
SEASONAL_PERIOD = {"week_current": "week", "week_next": "week",
                   "month_current": "month", "month_next": "month"}


def gate5_seasonal(response: dict, sel: Selection) -> list[Finding]:
    out: list[Finding] = []
    for where, sentence in _sentences(response):
        ids = [str(f) for f in (sentence.get("facts") or [])]
        want = set()
        for fid in ids:
            parts = fid.split(".")
            if len(parts) >= 2 and parts[0] == "seasonal":
                period = SEASONAL_PERIOD.get(parts[1])
                if period:
                    want.add(period)
        for period in sorted(want):
            prefix = f"seasonal_baseline.{period}."
            if not any(fid.startswith(prefix) for fid in ids):
                out.append(Finding(
                    5, "seasonal_no_baseline", where,
                    f"อ้างสถิติฤดูกาลราย{'สัปดาห์' if period == 'week' else 'เดือน'} "
                    f"แต่ไม่ได้อ้างค่าปกติ ({prefix}*) มาเทียบในประโยคเดียวกัน"))
    return out


# ---------------------------------------------------------------------------
# Gate 6 -- "the most" has to be the most
# ---------------------------------------------------------------------------

_EXTREME_RE = re.compile("|".join(
    re.escape(w) for w in sorted(MOST_WORDS + LEAST_WORDS + BOTTOM_WORDS,
                                 key=len, reverse=True)))


def _extreme_claims(text: str) -> list[tuple[str, bool, int, int]]:
    """ทุกคำ "ที่สุด" ในประโยค: (คำ, หมายถึงค่ามากที่สุดไหม, เริ่ม, จบ)"""
    masked = text
    for phrase in EXTREME_NOT_PEER:
        masked = masked.replace(phrase, " " * len(phrase))
    out = []
    for m in _EXTREME_RE.finditer(masked):
        word = m.group()
        before = masked[:m.start()].rstrip()
        down = any(before.endswith(w) for w in DOWN_BEFORE)
        if word in BOTTOM_WORDS:
            want_max = False
        elif word in LEAST_WORDS:
            want_max = down
        else:
            want_max = not down
        out.append((word, want_max, m.start(), m.end()))
    return out


# "[ตัวเลข] ซึ่งสูงที่สุด" ชี้กลับไปหาตัวเลขข้างหน้า ไม่ใช่ตัวถัดไป (25 ธ.ค. 2026:
# "21 วันอยู่ที่ -3.42% ซึ่งสูงที่สุด และ 1 วันอยู่ที่ -0.27%" เคยถูกจับคู่กับ -0.27)
# ระหว่างตัวเลขกับคำยอมแค่คำเชื่อมในรายการนี้ มีอย่างอื่นคั่น (เช่นชื่อกอง) = คนละเรื่อง
_POINTS_BACK_RE = re.compile(
    r"\d\s*(?:%|จุด|เท่า)?\s*\(?\s*(?:ซึ่ง|โดย)?\s*(?:ถือว่า|ถือเป็น|นับว่า|นับเป็น|เป็น)?\s*"
    r"(?:ค่า|ระดับ|ผลตอบแทน)?(?:ที่)?\s*(?:" + "|".join(sorted(DOWN_BEFORE, key=len, reverse=True)) + r")?\s*$")
# "ซึ่งสูงที่สุดที่ +2.19%": มีตัวเลขของตัวเองติดหลังคำ ตัวนั้นชนะเสมอ
_OWN_NUMBER_RE = re.compile(r"^\s*(?:อยู่)?(?:ที่|คือ)?\s*[+\-−]?\d")


def _tickers_in(text: str, universe) -> list[tuple[str, int]]:
    """ชื่อกองทุกตัวในข้อความ: (ชื่อ, ตำแหน่งที่จบ)"""
    return [(m.group(), m.end()) for m in re.finditer(r"(?<![A-Za-z0-9&])[A-Z]{2,5}(?![A-Za-z0-9])", text)
            if m.group() in universe]


def _own_clause(text: str, start: int, end: int) -> tuple[str, str]:
    """ข้อความก่อนและหลังคำ เฉพาะในอนุประโยคเดียวกัน"""
    before, after = text[:start], text[end:]
    before = before[max([0] + [before.rfind(w) + len(w) for w in CLAUSE_BREAKS if w in before]):]
    cuts = [i for i in (after.find(w) for w in CLAUSE_BREAKS) if i >= 0]
    return before, (after[:min(cuts)] if cuts else after)


# อันดับ "ทั้งลิสต์" ในแผ่นมีแต่ผลตอบแทน 21 วัน · คำเหล่านี้ใกล้คำ "ที่สุด" แปลว่า
# กำลังพูดถึงตัวชี้วัดหรือกรอบเวลาอื่น ซึ่งสองทางลัดข้างล่างพิสูจน์ให้ไม่ได้
_OTHER_METRIC_RE = re.compile(r"ปริมาณ|ผันผวน|ATR|ส่วนต่าง|ตำแหน่งราคา|สัปดาห์|เดือน|ปี|(?<!\d)(?!21\s*วัน)\d+\s*วัน")


def _about_other_metric(before: str, after: str) -> bool:
    near = re.split("และ|โดย|พร้อม|ซึ่ง", after)[0]
    return bool(_OTHER_METRIC_RE.search(before) or _OTHER_METRIC_RE.search(near))


# 26 ธ.ค. 2026: "IBIT, ETHA และ DBB ที่ลดลง -16.77%, -6.00% และ -4.18% ตามลำดับ โดย IBIT
# มีผลตอบแทนต่ำสุดของทั้งลิสต์" เป็นความจริง แต่ถูกตัดสินด้วยเลขของ DBB ซึ่งอยู่ใกล้คำกว่า
def _named_fact(text: str, start: int, end: int, cited: list, universe):
    """fact ของกองที่ถูกเอ่ยชื่อเป็นประธานของคำ "ที่สุด" โดยไม่มีเลขของตัวเองตามมา

    คืนค่าเฉพาะเมื่อเหลือคำตอบเดียว: กองนั้นมี fact ที่อ้างและเขียนเลขไว้ในประโยค
    แค่ตัวเดียว · มีหลายตัวแปลว่าไม่รู้ว่าหมายถึงกรอบเวลาไหน ให้กติกาเดิมตัดสิน
    """
    before, after = _own_clause(text, start, end)
    named = _tickers_in(before, universe)
    if not named or _numbers(before[named[-1][1]:]) or _about_other_metric(before[named[-1][1]:], after):
        return None
    m = NUMBER_RE.search(after)
    if _numbers(after) and not _tickers_in(after[:m.start()] if m else after, universe):
        return None           # เลขที่ตามมาเป็นของคำนี้เอง
    said = [n for n, _ in _numbers(text)]
    own = [f for f in cited if f.ticker == named[-1][0] and f.value is not None
           and any(_matches(n, f.value) or _matches(n, abs(f.value)) for n in said)]
    return own[0] if len({(f.id.split(".")[0], f.value) for f in own}) == 1 else None


# "อันดับ 1 สูงสุดของทั้งลิสต์" คือชื่อที่แผ่นตั้งให้ fact เอง (RANK_LABEL) · เลข 1 เคยถูก
# อ่านเป็นตัวเลขที่คำชี้กลับไปหา ประโยคที่ลอกป้ายมาตรงตัวจึงตก (26 ธ.ค. 2026 สองร่างติด)
_POSITION_RE = re.compile(r"(?:อันดับ|ลำดับ)(?:ที่)?\s*(\d+)\s*(?:ที่)?\s*$")


def _position_claim(text: str, start: int, end: int, want_max: bool,
                    cited: list, sel: Selection) -> str | None:
    """"อันดับ N สูงสุด/ต่ำสุด" ตรวจกับ fact อันดับ N ตรง ๆ

    None = ไม่ใช่รูปนี้หรือขอบเขตนี้ไม่มีลำดับให้ตรวจ ไปใช้กติกาปกติ ·
    "" = จริง · ข้อความอื่น = เหตุผลที่ไม่จริง
    """
    m = _POSITION_RE.search(text[:start])
    if not m:
        return None
    before, after = _own_clause(text, start, end)
    if "ทั้งลิสต์" not in after and "ทั้งหมด" not in after:
        return None
    n = int(m.group(1))
    first = _tickers_in(before, sel.universe)
    if _about_other_metric(before[first[-1][1]:] if first else before, after):
        return None
    named = first or _tickers_in(after, sel.universe)[:1]
    real = sel.by_id().get(f"rank.all_{'top' if want_max else 'bottom'}.{n}")
    if real is None or not named:
        return None
    ticker = named[-1][0]
    if ticker != real.ticker:
        return f"เขียนว่า {ticker} เป็นอันดับ {n} แต่อันดับ {n} จริงคือ {real.label} ({real.value:.2f})"
    return "" if any(f.ticker == ticker and f.value == real.value for f in cited) else None


def _claimed_fact(text: str, start: int, end: int, cited: list):
    """fact ที่คำ "ที่สุด" กำลังพูดถึง = ตัวเลขแรกหลังคำในอนุประโยคเดียวกัน
    ถ้าไม่มี หรือคำนั้นชี้กลับ ใช้ตัวเลขสุดท้ายก่อนคำ · ไม่มีเลยคืน None"""
    after = text[end:]
    cuts = [i for i in (after.find(w) for w in CLAUSE_BREAKS) if i >= 0]
    after = after[:min(cuts)] if cuts else after
    if _POINTS_BACK_RE.search(text[:start]) and not _OWN_NUMBER_RE.match(after):
        after = ""
    numbers = [n for n, _ in _numbers(after)][:1] or [n for n, _ in _numbers(text[:start])][-1:]
    for n in numbers:
        for f in cited:
            if f.value is not None and (_matches(n, f.value) or _matches(n, abs(f.value))):
                return f
    return None


def _peers(fact, text: str, want_max: bool, sel: Selection) -> list | None:
    """fact ตัวชี้วัดเดียวกันที่ต้องเทียบด้วย · None = แผ่นไม่มีพอให้ตัดสิน

    ขอบเขตมาจากคำในประโยค: แผ่นที่ส่งให้โมเดลมีทั้ง 93 กองเฉพาะปลายแถวของ
    ผลตอบแทน 21 วัน การอ้าง "ทั้งลิสต์" ของตัวชี้วัดอื่นจึงพิสูจน์ไม่ได้
    """
    head, _, rest = fact.id.partition(".")
    by_prefix = lambda p: [f for f in sel.facts if f.id.startswith(p) and f.value is not None]
    if head == "beta":
        return [f for f in by_prefix("beta.") if f.id.endswith("." + fact.id.split(".")[-1])]
    if head == "pair":
        return [f for f in by_prefix("pair.") if f.id.endswith("." + fact.id.split(".")[-1])]

    whole_list = "ทั้งลิสต์" in text or "ทั้งหมด" in text
    metric = "21d" if head == "rank" else fact.id.split(".")[-1]
    if metric == "21d" and head in ("rank", "ret"):
        if whole_list:
            return by_prefix("rank.all_")
        if head == "rank":
            group = rest.rsplit(".", 1)[0]
            if group in ("all_top", "all_bottom"):
                return by_prefix("rank.all_")
            if group in ("thematic_top", "thematic_bottom"):
                return by_prefix("rank.thematic_")
            if group == "broad_market" and not want_max:
                return None   # ส่งให้โมเดลแค่ห้าอันดับบน ท้ายแถวตัดสินไม่ได้
            return by_prefix(f"rank.{group}.")
    # นอกจากผลตอบแทน 21 วัน แผ่นที่ส่งมีแค่สินทรัพย์หลักกับกองหัวแถว จึงตัดสิน
    # คำที่สุดในขอบเขตอื่นไม่ได้
    other_scope = any(w in text for w in ("US Sector", "US sector", "ธีม", "ตลาดกว้าง"))
    if head not in ("ret", "retw", "risk", "volw") or whole_list or other_scope:
        return None
    peers = [f for f in by_prefix(head + ".") if f.id.split(".")[-1] == metric]
    if "ประเภทสินทรัพย์" in text:
        members = {f.ticker for f in by_prefix("rank.asset_class.")}
        if fact.ticker in members:
            peers = [f for f in peers if f.ticker in members]
    return peers


def gate6_extremes(response: dict, sel: Selection) -> list[Finding]:
    """คำ "มากที่สุด/สูงสุด/ต่ำสุด" ต้องเป็นที่สุดจริงเมื่อเทียบกับกองอื่นในแผ่น

    ตัดสินไม่ได้ก็กัก: คำที่สุดที่ไม่มีอะไรพิสูจน์คือคำที่คนอ่านจะเชื่อฟรี ·
    เสียค่าเท่ากับให้โมเดลเขียนใหม่หนึ่งรอบ (ดู MAX_REPAIRS ใน brief.py)
    """
    out: list[Finding] = []
    index = sel.by_id()
    for where, sentence in _sentences(response):
        text = str(sentence.get("text", ""))
        cited = [index[f] for f in (sentence.get("facts") or []) if f in index]
        for word, want_max, start, end in _extreme_claims(text):
            position = _position_claim(text, start, end, want_max, cited, sel)
            if position is not None:
                if position:
                    out.append(Finding(6, "false_extreme", where, position))
                continue
            fact = (_named_fact(text, start, end, cited, sel.universe)
                    or _claimed_fact(text, start, end, cited))
            peers = _peers(fact, text, want_max, sel) if fact is not None else None
            if not peers or len(peers) < 2:
                out.append(Finding(
                    6, "unproven_extreme", where,
                    f'ใช้คำว่า "{word}" แต่ไม่มี fact พอให้พิสูจน์ว่าเป็นที่สุดจริง '
                    "ให้บอกตัวเลขอย่างเดียว ไม่ต้องใช้คำนี้"))
                continue
            best = (max if want_max else min)(peers, key=lambda f: f.value)
            if abs(best.value - fact.value) > 1e-9:
                side = "มากที่สุด" if want_max else "น้อยที่สุด"
                out.append(Finding(
                    6, "false_extreme", where,
                    f'ใช้คำว่า "{word}" กับ {fact.label} ({fact.value:.2f}) แต่ค่าที่{side}จริงคือ '
                    f"{best.label} ({best.value:.2f})"))
    return out


# ---------------------------------------------------------------------------

def validate(response: dict, sel: Selection) -> list[Finding]:
    """Gates 1-6 over a model response. Empty list means publishable."""
    return (gate1_numbers(response, sel)
            + gate2_tickers(response, sel)
            + gate3_language(response)
            + gate4_adjectives(response, sel)
            + gate5_seasonal(response, sel)
            + gate6_extremes(response, sel))


def to_text(response: dict) -> str:
    """Flatten the structure into the Thai body stored in daily_brief.body_th."""
    parts = []
    for section in response.get("sections") or []:
        heading = str(section.get("heading", "")).strip()
        body = " ".join(str(s.get("text", "")).strip()
                        for s in (section.get("sentences") or []))
        parts.append(f"{heading}\n{body}".strip() if heading else body)
    return "\n\n".join(p for p in parts if p)
