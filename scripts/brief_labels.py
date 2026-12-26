"""เติมป้ายไทยหน้าชื่อย่อในบทสรุป: "GLD" -> "ทองคำ (GLD)"

โมเดลยังเขียนด้วยชื่อย่อเหมือนเดิม และด่านทุกตัวตรวจข้อความนั้น · ป้ายถูกเติม
**หลังผ่านด่านแล้ว** ด้วยโค้ดล้วน ป้ายจึงตรงกับตารางเสมอ ไม่ขึ้นกับว่าโมเดลจะลอก
ถูกหรือไม่ และเลขในป้าย ("S&P 500", "Duration ~7 ปี") ไม่ไปชนด่านตัวเลข

ตารางป้ายอยู่ config/labels_th.json ที่เดียว (เคาะ 26 ธ.ค. 2026) · กองที่ไม่มีป้าย
แสดงเป็นชื่อย่อเฉย ๆ บทสรุปไม่ล้มเพราะลืมเติมป้าย
"""
from __future__ import annotations

import json
import re
from pathlib import Path

LABELS_PATH = Path(__file__).resolve().parent.parent / "config" / "labels_th.json"


def load_labels(path: Path = LABELS_PATH) -> dict[str, str]:
    return json.loads(path.read_text(encoding="utf-8"))


def _annotate_text(text: str, labels: dict[str, str], seen: set[str]) -> str:
    # เฉพาะชื่อย่อที่ยืนเดี่ยว: ตัวอักษรอังกฤษหรือเลขติดกันคือคำอื่น (SMA200, SPYG)
    # ขอบคำแบบ \b ใช้กับภาษาไทยไม่ได้ เพราะพยัญชนะไทยนับเป็นตัวอักษรของคำ
    pattern = r"(?<![A-Za-z0-9&])(" + "|".join(sorted(map(re.escape, labels), key=len, reverse=True)) + r")(?![A-Za-z0-9])"

    def put(m):
        ticker = m.group(1)
        # โมเดลเขียนชื่อไว้เองแล้ว เช่น "ทองคำ (GLD)" · ใส่ป้ายซ้อนจะได้วงเล็บสองชั้น
        if text[m.start() - 1:m.start()] == "(" and text[m.end():m.end() + 1] == ")":
            seen.add(ticker)
            return ticker
        if ticker in seen:
            return ticker
        seen.add(ticker)
        return f"{labels[ticker]} ({ticker})"
    return re.sub(pattern, put, text)


def annotate(response: dict, labels: dict[str, str]) -> dict:
    """คืนสำเนาที่เติมป้ายตรงที่เอ่ยถึงครั้งแรกของแต่ละหัวข้อ

    ทุกหัวข้อเริ่มนับใหม่ เพราะคนอ่านมักข้ามไปอ่านหัวข้อที่สนใจ · ข้อความเดิมที่ด่าน
    ตรวจเก็บไว้ใน "raw" ของประโยคนั้น เพื่อให้ตรวจย้อนหลังด้วยด่านชุดเดิมได้
    """
    if not labels:
        return response
    sections = []
    for section in response.get("sections") or []:
        seen: set[str] = set()
        sentences = []
        for s in section.get("sentences") or []:
            raw = str(s.get("text", ""))
            text = _annotate_text(raw, labels, seen)
            sentences.append({**s, "text": text, "raw": raw} if text != raw else s)
        sections.append({**section, "sentences": sentences})
    return {**response, "sections": sections}
