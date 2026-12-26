#!/usr/bin/env python3
"""
Writes the daily market brief: reads the day's fact sheet, asks Gemini to turn
it into Thai prose, runs every sentence through the gates, and stores the
result -- published only if nothing was found.

What this script is NOT allowed to do: compute anything. Every number it can
talk about was produced by the database and frozen into daily_facts, and the
model is handed those numbers rather than asked to work any out. The gates then
check the prose back against the same sheet. If a figure appears here that the
sheet does not contain, that is a bug, not a judgement call.

A failed gate means the brief is held, not fixed. Yesterday's row is left
exactly as it is, the findings go to validation_log and to Telegram, and a
person decides what to do. The one thing the system never does is publish text
whose numbers it could not verify.

Env vars:
  SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY   the fact sheet and the brief table
  GEMINI_API_KEY                            the model
  GEMINI_MODEL                              optional override of the model id
  TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID      where the result is reported

Usage:
  python scripts/brief.py --ping        list the models this key may use, stop
  python scripts/brief.py --dry-run     build the prompt, print it, stop
  python scripts/brief.py --no-write    call the model and the gates, print, stop
  python scripts/brief.py               the whole thing
  python scripts/brief.py --force       rebuild even if the day already has one
                                        (a held result never replaces a published one)
  python scripts/brief.py --trade-date 2026-12-11 --force
                                        rebuild the brief of that data day
  python scripts/brief.py --weekly-only  write only when the week is over and
                                         the week's own data is on the sheet
"""
from __future__ import annotations

import json
import os
import re
import sys
import time
from datetime import date, datetime, timezone, timedelta

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import brief_facts as bf
import brief_gates as bg
import brief_labels as bl
import brief_prompt as bp
import notify

# Overridable so a model can be swapped from the workflow without a code change
# -- useful precisely when the configured one turns out not to exist.
MODEL = os.environ.get("GEMINI_MODEL") or "gemini-3.8-flash"

# Gemini 3 Flash thinks before answering and cannot be told to stop entirely --
# "low" is the floor the model accepts ("minimal" is rejected on 3.8 Flash, and
# thinkingBudget: 0 only works on the 2.5 family). The level matters for more
# than speed: thought tokens are spent out of maxOutputTokens, so a model left
# to think freely can use up the budget and return a truncated brief, or none.
THINKING_LEVEL = os.environ.get("GEMINI_THINKING_LEVEL") or "low"

# Generous on purpose. The brief itself is ~2k characters, but this ceiling is
# shared with the thinking above, and hitting it produces an empty answer that
# still costs money -- the opposite of a saving.
MAX_OUTPUT_TOKENS = 16384

API_BASE = "https://generativelanguage.googleapis.com/v1beta"
API_URL = API_BASE + "/models/{model}:generateContent"
LIST_URL = API_BASE + "/models"

# Split, because the two failures mean completely different things: a connect
# timeout says the runner cannot reach Google at all, a read timeout says it
# got through and the model is simply taking its time. The first run of this
# script hit a 120s read timeout and could not tell us which.
# Tried in order when the configured model is busy. Measured, not guessed: on
# 12 Nov gemini-3.8-flash returned 503 "high demand" on three runs in a row,
# once after holding the connection open for five minutes. Waiting longer on a
# swamped model is the one thing that reliably does not work -- a quieter
# model answers now. Older flash models carry far less traffic.
# 17 พ.ย. gemini-2.5-flash ตอบ 404 "no longer available to new users" ทั้งที่
# ยังโผล่ในรายการของ ListModels — รายการนั้นบอกว่า "มองเห็น" ไม่ได้บอกว่า
# "เรียกได้" · ชื่อที่ตายคาแถวทำให้รอบนั้นพังทั้งรอบ จึงถอดออกจากค่าตั้งต้น
# และให้ 404 เดินไปรุ่นถัดไปแทนการโยน error (ดู is_model_gone)
FALLBACK_MODELS = [m.strip() for m in
                   (os.environ.get("GEMINI_FALLBACK_MODELS")
                    or "gemini-3.7-flash,gemini-3.8-flash,gemini-3.5-flash")
                   .split(",")
                   if m.strip()]

CONNECT_TIMEOUT_S = 15

# Down from 300. With a fallback chain behind it, five minutes spent holding a
# queue open is five minutes not spent asking a model that would have answered.
READ_TIMEOUT_S = 180

# Statuses that mean "ask again later", not "you asked wrong". A 503 on a
# popular model is routine and clears in minutes; without this the brief that
# runs chained to the morning fetch would be lost on any busy day, and the
# fetch would go red for something that had nothing to do with the data.
RETRY_STATUSES = (429, 500, 502, 503, 504)

# Statuses that mean "this model id will not serve us" -- it never existed or
# Google retired it. Kept narrow on purpose: 404 is about the model named in
# the URL, so the next model in the chain may well answer. 403 is NOT here,
# because a rejected key is global -- walking the chain would turn a problem
# we must fix into a quiet green run.
GONE_STATUSES = (404,)
# 21 พ.ย. 2026 บทสรุปของสัปดาห์หายไปทั้งสัปดาห์ เพราะทั้งสี่รุ่นตอบ 503
# ทุกครั้ง · ของเดิมคือ 2 ครั้งต่อรุ่น รอ 15 วินาที = ทั้งโซ่กระจายเวลาได้
# ราวสองนาที ซึ่งสั้นกว่าช่วงที่ฝั่งโมเดลไม่ว่าง
#
# ทางแก้ไม่ใช่เพิ่มจำนวนครั้งเฉย ๆ เพราะเพดานจริงคือเวลา: หนึ่งครั้งที่
# หมดเวลารอกินเวลาเท่า READ_TIMEOUT_S (180 วินาที) ของเดิมจึงมีกรณีแย่สุด
# 4 รุ่น × (2 × 180 + 15) = 1,500 วินาที = 25 นาที ชิดเพดาน 30 นาทีของสเตป
# อยู่แล้ว · เพิ่มเป็น 3 ครั้งโดยไม่คุมเวลาจะได้ 41 นาที = เกินเพดาน
#
# จึงคุมด้วย "งบเวลาเดินทั้งโซ่" แทนการนับครั้ง: ลองได้เรื่อย ๆ จนงบหมด
# 503 ตอบกลับเร็ว (เป็นการปฏิเสธ ไม่ใช่การค้าง) เวลาเกือบทั้งหมดจึงไปอยู่กับ
# การรอระหว่างครั้ง = 720 วินาที (12 นาที) เทียบกับเดิม 60 วินาที = 12 เท่า
# ส่วนวันที่โมเดลค้าง งบจะตัดการเดินก่อนถึงเพดานสเตป
#
# ทำไม 15 ไม่ใช่ 20: งบตัดได้แค่ "การรอครั้งถัดไป" ไม่ใช่สายที่กำลังค้างอยู่
# และ _ask_one_model มีทาง with_retries ได้ถึง 3 รอบ (ถอด responseMimeType /
# ถอด thinkingConfig) ซึ่งรอบที่สองกับสามเริ่มยิงทันทีโดยไม่ผ่านด่านงบ
# เลวร้ายสุดจึงเป็น งบ + 3 × READ_TIMEOUT_S · ที่ 20 นาทีได้ 29 นาที ชิดเพดาน
# 30 นาทีเกินไป · ที่ 15 นาทีได้ 24 นาที และยังมากกว่าบันไดรอที่ตั้งใจให้เดิน
# ครบ (4 รุ่น × 180 วินาที = 12 นาที) จึงไม่ตัดสิ่งที่เพิ่งขยาย
WALK_BUDGET_S = 15 * 60
RETRY_WAITS_S = (15, 45, 120)

# ร่างที่ตกด่านถูกส่งกลับให้โมเดลแก้พร้อมเหตุผล ไม่เกินกี่ครั้ง (25 ธ.ค. 2026)
# ก่อนหน้านี้ร่างที่ตกรอรอบวันถัดไปซึ่งเขียนใหม่จากศูนย์โดยไม่รู้ว่าผิดอะไร จึงผิด
# ซ้ำที่เดิมได้ (DBC "ลดลงมากที่สุด" สองรอบติด) · ด่านยังเป็นคนตัดสินคนเดียว
MAX_REPAIRS = 2
# การแก้เป็นของแถม ห้ามพาสเตปชนเพดาน 30 นาที: เริ่มแก้ได้เมื่อใช้ไปไม่เกิน 12 นาที
# และครั้งหนึ่งเดินโซ่ได้ 60 วินาที · เลวร้ายสุดหนึ่งครั้งคือ 60 วินาที + 3 สายที่ค้าง
# สายละ READ_TIMEOUT_S = 10 นาที รวม 22 นาที
REPAIR_START_LIMIT_S = 12 * 60
REPAIR_BUDGET_S = 60

BANGKOK = timezone(timedelta(hours=7))


class ModelUnavailable(RuntimeError):
    """The API answered and said it cannot serve us right now.

    Separate from every other failure on purpose: nothing in this repo can fix
    it, so it must not be reported the same way as a broken sheet or a bad
    prompt, which can.
    """


# --------------------------------------------------------------------------
# the model call -- the only part of this file that touches the network
# --------------------------------------------------------------------------

def model_chain(primary: str = MODEL, fallbacks=None) -> list[str]:
    """The models to try, best first, each named once."""
    out: list[str] = []
    for m in [primary] + list(FALLBACK_MODELS if fallbacks is None else fallbacks):
        if m and m not in out:
            out.append(m)
    return out


def try_models(attempt, models, deadline=None, now=time.monotonic):
    """Runs attempt(model) down the chain, returning (result, the model used).

    Which model answered has to travel back to the caller: it is written into
    daily_brief.model, and a row that names the configured model while a
    fallback actually wrote it would quietly corrupt every later comparison
    between models.

    deadline คือค่า now() ที่ห้ามเดินเกิน · ตรวจก่อนจะขึ้นรุ่นถัดไปเท่านั้น
    ไม่ตัดรุ่นแรก เพราะงบที่หมดก่อนได้ลองอะไรเลยคือการตั้งงบผิด ไม่ใช่เหตุผล
    ที่จะไม่ลอง · now รับเข้ามาเพื่อให้เทสต์เดินนาฬิกาเองได้
    """
    last = None
    tried = []
    for model in models:
        if tried and deadline is not None and now() >= deadline:
            raise ModelUnavailable(
                f"งบเวลาหมดหลังลอง ({', '.join(tried)}) · ครั้งสุดท้าย: {last}")
        tried.append(model)
        try:
            return attempt(model), model
        except ModelUnavailable as exc:
            last = exc
            print(f"  {model} ไม่ว่าง ลองรุ่นถัดไป")
    raise ModelUnavailable(
        f"ลองครบทุกรุ่นแล้ว ({', '.join(tried)}) · ครั้งสุดท้าย: {last}")


def is_retryable(status: int) -> bool:
    return status in RETRY_STATUSES


def is_model_gone(status: int) -> bool:
    """True when the answer says this model id cannot serve us at all.

    Separate from is_retryable: waiting does not help, but the next model in
    the chain is worth trying immediately.
    """
    return status in GONE_STATUSES


def model_unavailable_message(trade_date: str, reason: str) -> str:
    """The Telegram line when no model answered.

    The reason travels into the text because the two causes need opposite
    responses: a busy model clears by itself, a retired model needs the
    GEMINI_MODEL / GEMINI_FALLBACK_MODELS secrets changed by hand. A message
    that always says "Google is busy" would hide the second one.
    """
    return (f"⏳ ยังไม่มีบทสรุปของข้อมูลวันที่ {trade_date}\n"
            f"{reason}\n"
            "ข้อมูลในแดชบอร์ดไม่มีปัญหา · สั่งสร้างใหม่ได้ที่ Actions → brief")


def with_retries(send, timeout_exc, waits=RETRY_WAITS_S, sleep=time.sleep,
                 deadline=None, now=time.monotonic):
    """Calls send() until it gives an answer worth keeping.

    Takes the sleeper and the timeout class as arguments so a test can run the
    whole ladder in no time at all and without the network -- a retry path that
    has never been exercised is a retry path that does not work.

    deadline ตัดการรอที่จะพาเลยงบ · ตรวจ "เวลานี้บวกเวลารอ" ไม่ใช่ "เวลานี้"
    เพราะการนอนรอจนเลยงบแล้วค่อยรู้ตัว คือการใช้งบที่ตั้งไว้ไม่ให้ใช้
    """
    note = ""
    for i in range(len(waits) + 1):
        if i:
            if deadline is not None and now() + waits[i - 1] > deadline:
                raise ModelUnavailable(
                    f"งบเวลาหมดก่อนจะลองครบ · ครั้งสุดท้าย: {note}")
            print(f"  {note} · รอ {waits[i - 1]} วินาทีแล้วลองใหม่ "
                  f"(ครั้งที่ {i} จาก {len(waits)})")
            sleep(waits[i - 1])
        try:
            r = send()
        except timeout_exc:
            note = f"หมดเวลารอคำตอบ ({READ_TIMEOUT_S} วินาที)"
            continue
        if not is_retryable(r.status_code):
            return r
        note = f"Gemini ตอบ HTTP {r.status_code} (ฝั่งโมเดลไม่ว่าง)"

    raise ModelUnavailable(
        f"เรียก Gemini ไม่สำเร็จหลังลอง {len(waits) + 1} ครั้ง · ครั้งสุดท้าย: {note}")


def build_body(system: str, user: str) -> dict:
    """The request, built without touching the network so a test can read it.

    Kept separate because every field in here has already cost us a run: the
    mime type, the token ceiling and the thinking level each decide whether an
    answer comes back at all, and none of them are visible in a log.
    """
    return {
        "system_instruction": {"parts": [{"text": system}]},
        "contents": [{"role": "user", "parts": [{"text": user}]}],
        "generationConfig": {
            "responseMimeType": "application/json",
            "maxOutputTokens": MAX_OUTPUT_TOKENS,
            "thinkingConfig": {"thinkingLevel": THINKING_LEVEL},
        },
    }


def extract_text(data: dict) -> str:
    """The model's text, or an error that says what actually went wrong.

    Worth the length. A brief cut off mid-thought arrives as a candidate with
    finishReason MAX_TOKENS and no usable text, and the obvious reading of that
    -- "the response shape is wrong" -- sends you looking at the parser instead
    of at the token ceiling. Thought parts are skipped rather than concatenated,
    so turning on thought summaries later cannot quietly corrupt the JSON.
    """
    cand = (data.get("candidates") or [{}])[0]
    reason = str(cand.get("finishReason") or "")
    parts = (cand.get("content") or {}).get("parts") or []
    text = "".join(p.get("text", "") for p in parts
                   if isinstance(p, dict) and not p.get("thought"))

    if reason == "MAX_TOKENS":
        usage = json.dumps(data.get("usageMetadata") or {}, ensure_ascii=False)
        raise RuntimeError(
            f"Gemini ชนเพดาน maxOutputTokens ({MAX_OUTPUT_TOKENS}) กลางทาง "
            f"— เพดานนี้นับ thought token ด้วย · usage={usage} · "
            f"ทางแก้: ลด GEMINI_THINKING_LEVEL (ตอนนี้ {THINKING_LEVEL}) "
            f"หรือเพิ่ม MAX_OUTPUT_TOKENS")

    if not text.strip():
        raise RuntimeError(
            f"Gemini ไม่ได้ส่งข้อความกลับมา (finishReason="
            f"{reason or 'ไม่ระบุ'}): {json.dumps(data, ensure_ascii=False)[:400]}")
    return text


def call_model(system: str, user: str, api_key: str, models=None,
               budget_s=WALK_BUDGET_S, now=time.monotonic):
    """Returns (the raw text the model produced, the model that produced it).

    The key travels in a header, never in the URL: Actions logs are public on
    this repo and a URL is the easiest thing in the world to end up in one.

    งบเวลาตั้งที่นี่ที่เดียวแล้วส่งต่อลงไปทั้งสองชั้น (เดินโซ่รุ่น และลองซ้ำ
    ในรุ่นเดียว) เพราะถ้าแต่ละชั้นตั้งงบของตัวเอง เวลารวมจะเป็นผลคูณที่ไม่มี
    ใครคุม · budget_s=None ปิดการคุมเวลา ใช้ในเทสต์ที่ไม่ได้ตรวจเรื่องนี้
    """
    deadline = None if budget_s is None else now() + budget_s
    return try_models(
        lambda model: _ask_one_model(system, user, api_key, model,
                                     deadline=deadline, now=now),
        models or model_chain(), deadline=deadline, now=now)


def _ask_one_model(system: str, user: str, api_key: str, model: str,
                   deadline=None, now=time.monotonic) -> str:
    import requests

    body = build_body(system, user)
    headers = {"x-goog-api-key": api_key, "Content-Type": "application/json"}
    url = API_URL.format(model=model)
    timeout = (CONNECT_TIMEOUT_S, READ_TIMEOUT_S)

    def post():
        started = time.monotonic()
        try:
            resp = requests.post(url, headers=headers, json=body, timeout=timeout)
        finally:
            # Printed whether it worked or not: how long the model actually
            # takes is the number that decides what the timeout should be.
            print(f"  เรียก {model} ใช้เวลา {time.monotonic() - started:.1f} วินาที")
        return resp

    r = with_retries(post, requests.Timeout, deadline=deadline, now=now)

    # Older endpoints reject responseMimeType. Losing it only means the model
    # may wrap its JSON in prose, which extract_json already copes with, so
    # one retry without it beats failing the day's brief over a field name.
    if r.status_code == 400 and "responseMimeType" in r.text:
        body["generationConfig"].pop("responseMimeType", None)
        r = with_retries(post, requests.Timeout, deadline=deadline, now=now)

    # Same reasoning for the thinking level: the field name and its allowed
    # values are model-specific, so a model swap could make it invalid. Losing
    # it costs speed and risks a truncated answer, both of which beat losing
    # the day's brief to a rejected field.
    if r.status_code == 400 and "thinking" in r.text.lower():
        print("  รุ่นนี้ไม่รับ thinkingConfig ถอดออกแล้วลองใหม่")
        body["generationConfig"].pop("thinkingConfig", None)
        r = with_retries(post, requests.Timeout, deadline=deadline, now=now)

    if is_model_gone(r.status_code):
        raise ModelUnavailable(
            f"{model} ใช้ไม่ได้แล้ว (HTTP {r.status_code}): {r.text[:160]}")

    if r.status_code != 200:
        raise RuntimeError(f"Gemini ตอบ HTTP {r.status_code}: {r.text[:400]}")

    return extract_text(r.json())


def usable_models(payload: dict) -> list[str]:
    """Model ids from a ListModels response that can actually generate text.

    Pure, so the shape of the answer is pinned by a test rather than by one
    lucky call.
    """
    out = []
    for m in payload.get("models") or []:
        name = str(m.get("name", ""))
        methods = m.get("supportedGenerationMethods") or m.get("supportedActions") or []
        if name.startswith("models/") and (not methods or "generateContent" in methods):
            out.append(name[len("models/"):])
    return sorted(out)


def ping(api_key: str) -> int:
    """Ask the API which models this key may use, and how fast it answers.

    This is the lightest call the API has. Running it separates three failures
    the generateContent timeout could not: a runner with no route to Google
    (this hangs too), a key without access (this returns 401/403), and a model
    name that does not exist (this answers fine and the name is missing from
    the list).
    """
    import requests

    started = time.monotonic()
    try:
        r = requests.get(LIST_URL, headers={"x-goog-api-key": api_key},
                         timeout=(CONNECT_TIMEOUT_S, 60))
    except requests.Timeout:
        print(f"หมดเวลาหลัง {time.monotonic() - started:.1f} วินาที — "
              "แม้แต่คำขอที่เบาที่สุดก็ไม่มีคำตอบ "
              "แปลว่าเครื่องที่รันออกไปหา Google ไม่ได้ ไม่ใช่เรื่องของโมเดลหรือกุญแจ")
        return 1

    print(f"ตอบกลับใน {time.monotonic() - started:.1f} วินาที · HTTP {r.status_code}")
    if r.status_code != 200:
        print(r.text[:400])
        return 1

    models = usable_models(r.json())
    print(f"รุ่นที่บัญชีนี้ใช้ได้ {len(models)} รุ่น:")
    for name in models:
        mark = "  <-- ที่ตั้งไว้ตอนนี้" if name == MODEL else ""
        print(f"  {name}{mark}")
    if MODEL not in models:
        print(f"\n*** {MODEL} ไม่อยู่ในรายการ — นี่คือสาเหตุ ***")
        print("ตั้ง GEMINI_MODEL ใน Secrets เป็นชื่อจากรายการข้างบน แล้วรันใหม่")
        return 1
    return 0


def extract_json(text: str) -> dict:
    """Parse the model's answer, tolerating a code fence around it."""
    stripped = text.strip()
    fence = re.match(r"^```(?:json)?\s*(.*?)\s*```$", stripped, re.S)
    if fence:
        stripped = fence.group(1)
    return json.loads(stripped)


# --------------------------------------------------------------------------
# database
# --------------------------------------------------------------------------

def client():
    from supabase import create_client
    url = os.environ.get("SUPABASE_URL")
    key = os.environ.get("SUPABASE_SERVICE_ROLE_KEY")
    if not url or not key:
        sys.exit("ERROR: SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY must be set.")
    return create_client(url, key)


def latest_trade_date(sb) -> str:
    return str((sb.rpc("data_as_of", {}).execute().data or {}).get("as_of"))


# ด่านเวลาของบทสรุปรายสัปดาห์ (มติ ข้อ 11 ฉบับแก้ 15 พ.ย. 2026)
#
# ครั้งแรกที่ออกแบบเรื่องนี้ ผมเสนอให้ตั้ง cron เป็นเช้าวันเสาร์ ซึ่งผิด:
# คิวของ GitHub Actions หน่วงจริงวัดได้ 7 ชม. 11 นาที เมื่อ 14 พ.ย. 2026
# (ตั้งไว้ 04:00 UTC เริ่มจริง 11:11 UTC) ดังนั้นเวลาที่ตั้งไว้ไม่ใช่เวลาที่
# งานรัน และงานที่ตั้งเช้าเสาร์อาจรันก่อนที่ข้อมูลวันศุกร์จะมาถึงก็ได้
#
# ทางที่เหลือคือเลิกถามปฏิทินของ runner ว่า "ถึงเวลาหรือยัง" แล้วถามข้อมูล
# แทนว่า "สัปดาห์นี้จบและข้อมูลของสัปดาห์นี้มาครบหรือยัง" งานจึงรันทุกวัน
# แล้วเขียนเฉพาะวันที่เงื่อนไขครบ ไม่ต้องพึ่งความแม่นของคิวเลย
def should_write_weekly(trade_date: str, now_utc: datetime) -> tuple[bool, str]:
    """เงื่อนไขสองข้อที่ต้องจริงพร้อมกัน ไม่มีการอ่านฐานข้อมูลหรือนาฬิกาในนี้

    1. วันนี้เป็นเสาร์หรืออาทิตย์ — สัปดาห์ของตลาดจบแล้ว
    2. วันข้อมูลล่าสุดอยู่ในสัปดาห์ ISO เดียวกับวันนี้ — ข้อมูลของสัปดาห์
       ที่กำลังจะสรุปมาถึงแล้วจริง

    ข้อ 1 อย่างเดียวไม่พอ: เสาร์ที่ข้อมูลวันศุกร์ยังไม่มา จะได้บทสรุปของ
    สัปดาห์ก่อนซ้ำอีกรอบ · ข้อ 2 อย่างเดียวไม่พอ: วันพุธก็อยู่ในสัปดาห์
    เดียวกับข้อมูลวันอังคาร

    และมีเส้นทางที่สาม — วันจันทร์คือรอบตามเก็บ: 21 พ.ย. 2026 ทั้งเสาร์และ
    อาทิตย์ยิงไม่ติดเพราะฝั่งโมเดลตอบ 503 บทสรุปของสัปดาห์นั้นจึงหายถาวร
    เพราะหน้าต่างมีแค่สองวัน · เช้าวันจันทร์ (UTC) ตลาดสหรัฐยังไม่ปิด
    วันข้อมูลล่าสุดจึงยังเป็นศุกร์ของสัปดาห์ที่จบแล้ว = สัปดาห์นั้นยังสรุปได้
    ให้โอกาสที่สามโดยไม่ต้องรอคนมากดเอง
    ⚠️ อังคารขึ้นไปไม่เปิด เพราะพอข้อมูลวันจันทร์ลง วันล่าสุดจะขยับเข้า
    สัปดาห์ใหม่ เงื่อนไขนี้จึงไม่มีทางจริงอีก · การตามเก็บหลังจันทร์ต้อง
    เลือกวันเป้าหมายเองแทนการใช้วันล่าสุด ซึ่งเป็นงานคนละขนาด (ยังไม่ทำ)
    """
    td = date.fromisoformat(trade_date)
    week_td = td.isocalendar()[:2]
    today = now_utc.date()
    week_now = today.isocalendar()[:2]

    if now_utc.weekday() in (5, 6):
        if week_td != week_now:
            return False, (f"ข้อมูลล่าสุด {trade_date} อยู่สัปดาห์ที่ {week_td[1]}/"
                           f"{week_td[0]} แต่วันนี้สัปดาห์ที่ {week_now[1]}/"
                           f"{week_now[0]} — ข้อมูลของสัปดาห์นี้ยังไม่มา")
        return True, ""

    if now_utc.weekday() == 0:
        week_prev = (today - timedelta(days=3)).isocalendar()[:2]
        if week_td == week_prev:
            return True, ""
        return False, (f"จันทร์เป็นรอบตามเก็บ แต่ข้อมูลล่าสุด {trade_date} "
                       f"อยู่สัปดาห์ที่ {week_td[1]}/{week_td[0]} ไม่ใช่สัปดาห์ที่"
                       f" {week_prev[1]}/{week_prev[0]} ที่จบไปแล้ว")

    return False, "ยังไม่ถึงเสาร์-อาทิตย์ (UTC) — บทสรุปเป็นรายสัปดาห์"


# เหตุผลที่ build_daily_facts ปฏิเสธ "ตามการออกแบบ" ไม่ใช่เพราะพัง
# ด่านความครบของรอบ B1 ทำงานถูกต้องเมื่อมันปฏิเสธ งานจึงต้องไม่แดง
# มิฉะนั้นไฟแดงที่ถูกต้องกับไฟแดงที่เป็นบั๊กจะหน้าตาเหมือนกันทุกวัน
# (scripts/build_facts.py ถือกติกาเดียวกันนี้ตั้งแต่รอบ B1)
# "ราคายังไม่นิ่ง" มาจากด่านของรอบ N1 (25 ธ.ค. 2026) — ราคาของวันนั้นยังถูกดึงก่อน
# ตลาดปิด + 6 ชม. · รอบถัดไปจะดึงซ้ำเองภายใน 10 วัน จึงเป็นการรอ ไม่ใช่การพัง
BY_DESIGN_PREFIXES = ("ข้อมูลไม่ครบ", "ยังไม่ถึงเวลา", "ราคายังไม่นิ่ง")


def ensure_sheet(sb, trade_date: str) -> tuple[dict | None, str]:
    """Build the sheet if pg_cron has not got to it yet, then read it back.

    Calling the same function pg_cron calls -- not a second implementation of
    it -- is what keeps this safe to run at any hour (rule 7.2).

    คืนทั้งแผ่นและเหตุผลที่ฐานข้อมูลให้มา เพราะผู้เรียกต้องแยกให้ออกว่า
    "ไม่มีแผ่นเพราะด่านปฏิเสธ" (ปกติ) กับ "ไม่มีแผ่นเพราะพัง" (ต้องแดง)
    """
    res = sb.rpc("build_daily_facts",
                 {"p_trade_date": trade_date, "p_force": False}).execute()
    rows_rpc = res.data if isinstance(res.data, list) else []
    reason = str((rows_rpc[0] or {}).get("reason") or "") if rows_rpc else ""
    rows = (sb.table("daily_facts").select("facts")
            .eq("trade_date", trade_date).limit(1).execute().data)
    return (rows[0]["facts"] if rows else None), reason


def refusal_is_by_design(reason: str) -> bool:
    return any(reason.startswith(p) for p in BY_DESIGN_PREFIXES)


def existing_brief(sb, trade_date: str) -> dict | None:
    rows = (sb.table("daily_brief").select("id,status")
            .eq("trade_date", trade_date).limit(1).execute().data)
    return rows[0] if rows else None


def should_skip_published(prior: dict | None, force: bool) -> bool:
    """ฉบับที่เผยแพร่แล้วของวันข้อมูลเดียวกัน ต้องไม่ถูกสร้างทับโดยรอบปกติ

    ฟังก์ชันบริสุทธิ์ ไม่อ่านฐานข้อมูลและไม่อ่านนาฬิกา เหมือน
    should_write_weekly() เพื่อให้เทสต์จับได้ว่าเงื่อนไขยังอยู่

    ทำไมต้องมี: มติ 17 ให้งานรันทุกวันแล้วตัดสินจากข้อมูล ซึ่งทำให้ "เสาร์"
    กับ "อาทิตย์" ผ่านเงื่อนไขรอบเขียนด้วย trade_date เดียวกัน (วันศุกร์อยู่
    สัปดาห์ ISO เดียวกับทั้งสองวัน) · ถ้าไม่มีด่านนี้ อาทิตย์จะเรียกโมเดลใหม่
    แล้ว store() จะ update ทับแถวของเสาร์ ซึ่งหายถาวรเพราะยังไม่มีประวัติ
    revision (ข้อ 11.6) · ออกก่อนเรียกโมเดลด้วย จึงไม่เสียโควตาเปล่า

    force ยังข้ามด่านนี้ได้โดยตั้งใจ (ใช้กดสร้างใหม่ตอนแก้ของพัง) แต่นั่น
    หมายความว่า force ที่ไม่ได้ติ๊ก no-write จะทับฉบับที่เผยแพร่จริง
    """
    return bool(prior) and prior.get("status") == "published" and not force


def keeps_published(prior: dict | None, status: str) -> bool:
    """True = ห้ามเขียน: ฉบับใหม่ไม่ผ่านด่าน แต่วันนั้นมีฉบับที่เผยแพร่อยู่แล้ว

    ฉบับที่ตกด่านไม่เผยแพร่และไม่ลบฉบับก่อนหน้า · ก่อนรอบ N1 กติกานี้ถูก
    บังคับด้วย should_skip_published() เท่านั้น ซึ่ง --force ข้ามได้ ·
    รอบ N1 ต้องใช้ --force รันบทสรุป 11 ธ.ค. ซ้ำบนแผ่นที่สร้างใหม่ ถ้ารอบนั้น
    ตกด่าน store() จะ update แถวที่เผยแพร่อยู่ให้กลายเป็น held และหน้าเว็บจะไม่มี
    บทสรุปของวันนั้นเลย · ฟังก์ชันนี้ปิดทางนั้นแม้ใช้ --force
    """
    return bool(prior) and prior.get("status") == "published" and status != "published"


def parse_trade_date_arg(args: list[str]) -> str | None:
    """--trade-date YYYY-MM-DD หรือ --trade-date=YYYY-MM-DD · ไม่ระบุ = None

    ใช้รันบทสรุปของวันที่ไม่ใช่วันล่าสุด (เช่นสร้างฉบับ 11 ธ.ค. ใหม่หลังแก้แผ่น)
    """
    for i, a in enumerate(args):
        if a.startswith("--trade-date="):
            v = a.split("=", 1)[1]
        elif a == "--trade-date":
            v = args[i + 1] if i + 1 < len(args) else ""
        else:
            continue
        try:
            return date.fromisoformat(v.strip()).isoformat()
        except ValueError:
            sys.exit(f"ERROR: --trade-date ต้องเป็น YYYY-MM-DD (ได้ {v!r})")
    return None


def store(sb, trade_date: str, row: dict, existing: dict | None) -> None:
    if existing:
        sb.table("daily_brief").update(row).eq("id", existing["id"]).execute()
    else:
        sb.table("daily_brief").insert({**row, "trade_date": trade_date}).execute()


# --------------------------------------------------------------------------
# messages
# --------------------------------------------------------------------------

def published_message(trade_date: str, body: str, repairs: int = 0) -> str:
    how = f" (หลังแก้ {repairs} ครั้ง)" if repairs else ""
    return f"📝 บทสรุปข้อมูลวันที่ {trade_date} ผ่านด่านครบ{how}\n\n{body}"


def held_message(trade_date: str, findings: list[bg.Finding], repairs: int = 0) -> str:
    lines = [f"⛔ บทสรุปข้อมูลวันที่ {trade_date} ไม่ผ่านด่าน {len(findings)} จุด "
             + (f"แม้ให้แก้แล้ว {repairs} ครั้ง " if repairs else "")
             + "ยังไม่เผยแพร่ ฉบับก่อนหน้าไม่ถูกแตะ", ""]
    lines += [f.line() for f in findings[:12]]
    if len(findings) > 12:
        lines.append(f"… และอีก {len(findings) - 12} จุด (ดูใน validation_log)")
    return "\n".join(lines)


# --------------------------------------------------------------------------

def failed_lines(response: dict, findings: list) -> list[dict]:
    """เหตุผลที่ตก คู่กับประโยคเดิมที่ทำให้ตก

    เก็บประโยคด้วย เพราะเหตุผลอย่างเดียวบอกไม่ได้ว่าโมเดลเขียนผิดหรือด่านอ่านผิด
    """
    said = {where: str(s.get("text", "")) for where, s in bg._sentences(response)}
    return [{"finding": f.line(), "sentence": said.get(f.where, "")} for f in findings]


def with_labels(response: dict, universe) -> dict:
    """เติมป้ายไทยให้ฉบับที่ผ่านด่านแล้ว · ป้ายเป็นของแถม อ่านไม่ได้ก็เผยแพร่ชื่อย่อเดิม"""
    try:
        labels = bl.load_labels()
    except (OSError, ValueError) as exc:
        print(f"อ่านป้ายไทยไม่ได้ ใช้ชื่อย่อเดิม: {exc}")
        return response
    missing = sorted(set(universe) - set(labels))
    if missing:
        print("กองที่ยังไม่มีป้ายไทย (เติมที่ config/labels_th.json): " + " ".join(missing))
    return bl.annotate(response, labels)


def message_parts(text: str, limit: int = notify.MAX_MESSAGE_CHARS) -> list[str]:
    """แบ่งข้อความยาวที่รอยต่อหัวข้อ · notify.send ตัดท้ายทิ้งเมื่อเกินเพดาน Telegram

    ป้ายไทยทำให้บทสรุปยาวขึ้นราวหนึ่งในสิบ ฉบับที่เคยพอดีจึงอาจเสียหัวข้อท้าย ๆ
    """
    parts: list[str] = []
    for block in text.split("\n\n"):
        if parts and len(parts[-1]) + 2 + len(block) <= limit:
            parts[-1] += "\n\n" + block
        else:
            parts.append(block)
    return parts


def repair_until_clean(response: dict, findings: list, model: str, redo, check,
                       may_start, max_repairs: int = MAX_REPAIRS):
    """ส่งร่างที่ตกด่านกลับไปแก้จนกว่าจะผ่าน หรือครบจำนวนครั้ง

    คืน (ร่างสุดท้าย, สิ่งที่ยังไม่ผ่าน, รุ่นที่เขียน, เหตุผลที่ร่างก่อน ๆ ตก)
    redo(response, findings) -> (ร่างใหม่, รุ่น) · check คือทุกด่านบนทั้งฉบับ ไม่ใช่
    เฉพาะประโยคที่แก้ เพราะแก้จุดหนึ่งอาจพังอีกจุด · แก้ไม่สำเร็จด้วยเหตุใดก็ตาม
    ต้องไม่ทำให้ร่างเดิมกับเหตุผลของมันหายไป
    """
    history = []
    while findings and len(history) < max_repairs:
        if not may_start():
            print("  ไม่เหลือเวลาพอให้แก้ร่างอีกรอบ")
            break
        print(f"\nร่างไม่ผ่าน {len(findings)} จุด · ส่งกลับไปแก้ครั้งที่ {len(history) + 1}")
        for row in failed_lines(response, findings):
            print(f"{row['finding']}\n    ประโยคเดิม: {row['sentence']}")
        # จับทุกชนิดโดยตั้งใจ (เน็ตหลุด โมเดลไม่ว่าง ไม่ใช่ JSON โครงผิดรูป): การแก้
        # เป็นของแถม ถ้าปล่อยให้ล้ม จะไม่เหลือทั้งแถวในฐานข้อมูลและข้อความใน Telegram
        try:
            fixed, fixed_model = redo(response, findings)
            left = check(fixed) if isinstance(fixed, dict) else []
        except Exception as exc:  # noqa: BLE001
            print(f"  แก้ไม่สำเร็จ ใช้ร่างเดิม: {type(exc).__name__}: {exc}")
            break
        if not isinstance(fixed, dict) or not fixed.get("sections"):
            print("  ร่างที่แก้มาไม่มีเนื้อหา ใช้ร่างเดิม")
            break
        history.append(failed_lines(response, findings))
        response, model, findings = fixed, fixed_model, left
    return response, findings, model, history


def main() -> int:
    args = sys.argv[1:]
    dry_run = "--dry-run" in args
    no_write = "--no-write" in args
    force = "--force" in args
    weekly_only = "--weekly-only" in args

    # Needs neither the database nor a fact sheet: it answers "can this runner
    # talk to Gemini at all, and under what model name".
    if "--ping" in args:
        key = os.environ.get("GEMINI_API_KEY")
        if not key:
            sys.exit("ERROR: GEMINI_API_KEY must be set.")
        print(f"รุ่นที่ตั้งไว้: {MODEL}")
        return ping(key)

    sb = client()
    trade_date = parse_trade_date_arg(args) or latest_trade_date(sb)
    if not trade_date or trade_date == "None":
        print("ไม่ทราบวันที่ล่าสุดของข้อมูล — data_as_of() ไม่คืนค่า")
        return 1
    print(f"วันที่ของข้อมูล: {trade_date}")

    if weekly_only and not force:
        ok, why = should_write_weekly(trade_date, datetime.now(timezone.utc))
        if not ok:
            print(f"ยังไม่ถึงรอบเขียน: {why}")
            return 0

    prior = existing_brief(sb, trade_date)
    if should_skip_published(prior, force):
        # Weekends and holidays land here: data_as_of() still points at the
        # last trading day, whose brief was published when it was new.
        print(f"มีบทสรุปที่เผยแพร่แล้วของวันที่ {trade_date} — ไม่ทำซ้ำ")
        return 0

    sheet, reason = ensure_sheet(sb, trade_date)
    if sheet is None:
        if refusal_is_by_design(reason):
            # ด่านของฐานข้อมูลปฏิเสธอย่างถูกต้อง ไม่ใช่ความผิดพลาด
            print(f"ยังไม่มีแผ่น fact ของวันที่ {trade_date} · {reason}")
            return 0
        print(f"ไม่มีแผ่น fact ของวันที่ {trade_date} และสร้างไม่สำเร็จ"
              + (f" · {reason}" if reason else ""))
        return 1

    g0 = bg.gate0_sheet(sheet, trade_date, bf.missing_groups(sheet))
    if g0:
        for f in g0:
            print(f.line())
        if not (dry_run or no_write):
            notify.send(held_message(trade_date, g0))
        # แผ่นไม่พร้อมคือเหตุผลที่จะ "ไม่เขียน" ไม่ใช่เหตุผลที่จะให้งานแดง
        # แจ้งทาง Telegram แล้ว คนเห็นแน่นอนกว่าไอคอนแดงใน Actions
        return 0

    sel = bf.select_facts(sheet)
    user = bp.build_user(sel)
    print(f"fact ที่ส่งให้โมเดล: {len(sel.facts)} รายการ · "
          f"prompt {len(bp.SYSTEM) + len(user):,} ตัวอักษร")

    if dry_run:
        print("\n----- system -----\n" + bp.SYSTEM)
        print("\n----- user -----\n" + user)
        return 0

    api_key = os.environ.get("GEMINI_API_KEY")
    if not api_key:
        sys.exit("ERROR: GEMINI_API_KEY must be set.")

    started = time.monotonic()
    try:
        raw, model_used = call_model(bp.SYSTEM, user, api_key)
    except ModelUnavailable as exc:
        # Deliberately not a failure. The sheet is fine, the prompt is fine,
        # the gates are fine -- Google is busy. Going red here would put a red
        # mark on the morning fetch for something no one can act on, and a red
        # that no one can act on is a red that stops being read.
        print(f"โมเดลไม่ว่าง: {exc}")
        if not no_write:
            notify.send(model_unavailable_message(trade_date, str(exc)))
        return 0

    try:
        response = extract_json(raw)
    except json.JSONDecodeError as exc:
        print(f"โมเดลไม่ได้คืน JSON ที่อ่านได้: {exc}\n{raw[:500]}")
        if not no_write:
            notify.send(f"⛔ บทสรุปข้อมูลวันที่ {trade_date}: โมเดลไม่ได้คืน JSON ที่อ่านได้")
        return 1

    def redo(draft, why):
        text, model = call_model(bp.SYSTEM, bp.build_repair(user, draft, why), api_key,
                                 budget_s=REPAIR_BUDGET_S)
        return extract_json(text), model

    response, findings, model_used, history = repair_until_clean(
        response, bg.validate(response, sel), model_used, redo,
        lambda r: bg.validate(r, sel),
        lambda: time.monotonic() - started < REPAIR_START_LIMIT_S)
    status = "published" if not findings else "held"
    # ฉบับที่ตกด่านไม่เติมป้าย: คนที่มาไล่ดูต้องเห็นข้อความเดียวกับที่ด่านเห็น
    if status == "published":
        response = with_labels(response, sel.universe)
    body = bg.to_text(response)

    print(f"\n----- บทสรุป ({status}) · {model_used} -----\n{body}\n")
    for f in findings:
        print(f.line())

    if no_write:
        print("\n(--no-write: ไม่เขียนฐานข้อมูล ไม่ส่ง Telegram)")
        return 0

    if history:
        print(f"ให้โมเดลแก้ไป {len(history)} ครั้ง · "
              + ("ผ่านแล้ว" if not findings else "ยังไม่ผ่าน"))

    if keeps_published(prior, status):
        print(f"ฉบับใหม่ไม่ผ่านด่าน · ฉบับที่เผยแพร่ของวันที่ {trade_date} ยังอยู่ ไม่เขียนทับ")
        notify.send(held_message(trade_date, findings, len(history))
                    + "\n\nฉบับที่เผยแพร่อยู่แล้วของวันนี้ไม่ถูกแตะ")
        return 0

    store(sb, trade_date, {
        "publish_date": date.today().isoformat(),
        "body_th": body,
        # เหตุผลที่ร่างก่อน ๆ ตก เก็บไว้นับว่าโมเดลพลาดแบบไหนบ่อย · หน้าเว็บไม่อ่านคีย์นี้
        "body_json": {**response, "repairs": history} if history else response,
        "model": model_used,
        "prompt_version": bp.PROMPT_VERSION,
        "status": status,
        "validation_log": [f.__dict__ for f in findings],
    }, prior)

    for part in message_parts(
            published_message(trade_date, body, len(history)) if status == "published"
            else held_message(trade_date, findings, len(history))):
        notify.send(part)
    print(f"บันทึกแล้ว · สถานะ {status} · "
          f"{datetime.now(BANGKOK).strftime('%-d %b %H:%M')}")
    # A held brief is the system working, not the system breaking: the gates
    # did their job and Telegram carries the reason. The same now goes for a
    # model that is simply busy. Only a failure someone here can act on --
    # no sheet, a rejected key, an answer that is not JSON -- returns non-zero,
    # so a red run keeps meaning "something needs fixing".
    return 0


if __name__ == "__main__":
    sys.exit(main())
