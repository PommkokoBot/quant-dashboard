"""รายการจุดที่จะทุบ สำหรับชุด watchdog_1b

แต่ละรายการคือ (ชื่อ, ทุบอะไร, จุดยึดที่ต้องเจอ "หนึ่งที่เท่านั้น", ของที่เอาไปแทน)
ตัวขับอยู่ที่ tests/sql/mutate.py — มันจะรายงาน BROKEN ถ้าจุดยึดหาไม่เจอหรือเจอหลายที่
"""

MUTANTS = [
    (
        'W1',
        'ถอดเงื่อนไข "กองไม่มีบาร์วันนั้น" — นับทุกวันของ SPY ในช่วงเป็นรู',
        "  where not exists (select 1 from public.ohlcv_daily h\n"
        "                    where h.instrument_id = span.instrument_id and h.date = s.date)",
        "  where true",
    ),
    (
        'W2',
        'นับรูของกองที่ปิดใช้ด้วย',
        "    join public.instruments i on i.id = o.instrument_id\n"
        "    where i.is_active\n"
        "    group by o.instrument_id",
        "    join public.instruments i on i.id = o.instrument_id\n"
        "    where true\n"
        "    group by o.instrument_id",
    ),
    (
        'W3',
        'ใช้ช่วงของ SPY ทั้งหมดแทนช่วงของกอง — กองที่เริ่มทีหลังจะมีรูปลอม',
        "  join public.ohlcv_daily s on s.date between span.lo and span.hi",
        "  join public.ohlcv_daily s on true",
    ),
    (
        'W4',
        'ด่าน bars_ahead_of_spy ไม่มีวันดัง',
        "  select 'bars_ahead_of_spy',\n"
        "         case when count(*) = 0 then 'ok' else 'warn' end,",
        "  select 'bars_ahead_of_spy',\n"
        "         'ok',",
    ),
    (
        'W5',
        'bars_ahead_of_spy นับกองที่ปิดใช้ด้วย',
        "  join public.instruments i on i.id = o.instrument_id\n"
        "  where i.is_active\n"
        "    and not exists",
        "  join public.instruments i on i.id = o.instrument_id\n"
        "  where true\n"
        "    and not exists",
    ),
    (
        'W6',
        'ย้อนด่าน 4 กลับไปเป็นนิยามเดิมที่ลบจำนวนแล้วหักล้างกันได้ (ตัว N2 เอง)',
        "  select 'missing_trading_days',\n"
        "         case when count(*) = 0 then 'ok' else 'warn' end,\n"
        "         count(*),\n"
        "         'SPY trading days with no bar, between an instrument''s first and last bar'\n"
        "  from (\n"
        "    select o.instrument_id, min(o.date) as lo, max(o.date) as hi\n"
        "    from public.ohlcv_daily o\n"
        "    join public.instruments i on i.id = o.instrument_id\n"
        "    where i.is_active\n"
        "    group by o.instrument_id\n"
        "  ) span\n"
        "  join public.ohlcv_daily s on s.date between span.lo and span.hi\n"
        "  join public.instruments si on si.id = s.instrument_id and si.ticker = 'SPY'\n"
        "  where not exists (select 1 from public.ohlcv_daily h\n"
        "                    where h.instrument_id = span.instrument_id and h.date = s.date)",
        "  select 'missing_trading_days',\n"
        "         case when coalesce(sum(miss), 0) = 0 then 'ok' else 'warn' end,\n"
        "         coalesce(sum(miss), 0),\n"
        "         'SPY trading days with no bar, between an instrument''s first and last bar'\n"
        "  from (\n"
        "    select (select count(*) from public.ohlcv_daily s\n"
        "             join public.instruments si on si.id = s.instrument_id\n"
        "            where si.ticker = 'SPY' and s.date between min(o.date) and max(o.date))\n"
        "           - count(*) as miss\n"
        "    from public.ohlcv_daily o\n"
        "    join public.instruments i on i.id = o.instrument_id\n"
        "    where i.is_active\n"
        "    group by o.instrument_id\n"
        "  ) h",
    ),
    (
        'W7',
        'ลืม set search_path ใน data_integrity_report — create or replace ล้าง proconfig ทิ้ง (กติกา §7.4.1)',
        "create or replace function public.data_integrity_report()\n"
        " returns table(check_name text, status text, bad_rows bigint, detail text)\n"
        " language sql\n"
        " stable\n"
        " set search_path to 'public', 'pg_temp'\n",
        "create or replace function public.data_integrity_report()\n"
        " returns table(check_name text, status text, bad_rows bigint, detail text)\n"
        " language sql\n"
        " stable\n",
    ),
    (
        'W8',
        'คืนแค่ชื่อฟังก์ชัน ไม่ใช่ลายเซ็น — ค่าคงที่ใน watchdog จะหาไม่เจอ',
        "  select p.oid::regprocedure::text,",
        "  select p.proname::text,",
    ),
    (
        'W9',
        'ฟังก์ชันที่ไม่มีค่าติดได้ null แทน array ว่าง',
        "         coalesce(p.proconfig, '{}'::text[])",
        "         p.proconfig",
    ),
    (
        'W10',
        'รวมฟังก์ชันจากทุก schema',
        "  where n.nspname = 'public'\n  order by 1;",
        "  where true\n  order by 1;",
    ),
    (
        'W11',
        'ไม่ถอนสิทธิ์ — anon/authenticated/PUBLIC ยังเรียกได้',
        "revoke all on function public.function_settings() from public, anon, authenticated;",
        "-- (ตัดทิ้งโดยมิวแทนต์)",
    ),
    (
        'W12',
        'ไม่ให้สิทธิ์ service_role — watchdog เรียกไม่ได้',
        "grant execute on function public.function_settings() to service_role;",
        "-- (ตัดทิ้งโดยมิวแทนต์)",
    ),
]
