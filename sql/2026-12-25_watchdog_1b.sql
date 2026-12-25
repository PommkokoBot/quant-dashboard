-- =====================================================================
-- รอบ 1b — ด่าน proconfig ของ watchdog + แก้ N2 ของด่านความถูกต้อง
-- 2026-12-25 · วางใน Supabase SQL Editor แล้วกด Run ทั้งไฟล์ · รันซ้ำได้ทั้งไฟล์
-- =====================================================================
--
-- ไฟล์นี้ทำสองอย่าง และไม่สร้าง ไม่ลบ ไม่แก้ข้อมูลแถวใดเลย
--
-- (1) แทนที่ public.data_integrity_report()
--
--     ⚠️ ฟังก์ชันนี้ไม่เคยมีไฟล์ใน repo มาก่อน — มีอยู่แค่ในฐานข้อมูล
--        ไฟล์นี้จึงเป็นบันทึกฉบับแรกของมัน · นิยามก่อนหน้า (อ่านจาก prod ผ่าน
--        pg_get_functiondef เมื่อ 24 ธ.ค. 2026) เก็บไว้ทุกตัวอักษรใน
--        tests/sql/watchdog_1b/fixture.sql ในชื่อ legacy.data_integrity_report_v1
--
--     ด่านที่ 1-3 และ 5 (nulls · impossible_bars · adjustment_consistency ·
--     zero_volume_recent) เหมือนเดิมทุกตัวอักษร · ที่เปลี่ยนมีสองจุด
--
--     ก. missing_trading_days — แก้ N2
--        ของเดิมคิด "จำนวนวันของ SPY ในช่วงของกอง ลบ จำนวนบาร์ของกอง" แล้วรวม
--        ทุกกอง · กองที่มีบาร์ในวันที่ SPY ไม่มีจะได้ค่าติดลบ แล้วไปหักล้างรูของ
--        กองอื่นจนผลรวมเป็น 0 และขึ้น "ok" ทั้งที่มีปัญหาสองที่ · เกิดในกองเดียว
--        ก็ได้ (ขาด 1 วัน เกิน 1 วัน = 0)
--        ของใหม่นับตรง ๆ ว่า "วันของ SPY วันไหน ที่อยู่ในช่วงของกองนั้น แต่กอง
--        นั้นไม่มีบาร์" จึงไม่มีอะไรให้หักล้าง
--        ⚠️ ความหมายของ bad_rows เปลี่ยนจาก "ผลรวมสุทธิ" เป็น "จำนวนคู่
--           (กอง, วัน) ที่ขาดจริง" · วัดบน prod 24 ธ.ค. ได้ 0 ทั้งสองนิยาม
--
--     ข. bars_ahead_of_spy — ด่านใหม่ ระดับ warn
--        นับบาร์ของกองที่เปิดใช้ ในวันที่ SPY ไม่มีบาร์ · เคยถูกซ่อนอยู่ในค่า
--        ติดลบของข้อ ก. · ถ้า SPY เองขาดวันหนึ่ง ด่านนี้จะนับทุกกองที่มีวันนั้น
--        ซึ่งเป็นสัญญาณที่ถูก (ปฏิทินอ้างอิงของด่านวันที่ขาดเพี้ยนไปแล้ว)
--        ด่านความถูกต้องจึงมี 6 ตัว · integrity_log จะได้วันละ 6 แถวแทน 5
--
-- (2) สร้าง public.function_settings() — ให้ watchdog อ่าน proconfig ได้
--
--     watchdog อ่านฐานข้อมูลผ่าน PostgREST เท่านั้น จึงมองไม่เห็น pg_catalog ·
--     ฟังก์ชันนี้คืน "ลายเซ็นฟังก์ชัน + ค่าที่ติดกับฟังก์ชัน" ของทุกฟังก์ชันใน
--     public · รายชื่อว่าฟังก์ชันไหนต้องมีค่าอะไร อยู่บนหัว scripts/watchdog.py
--     ที่เดียว (กติกา §7.5) ไม่ฝังไว้ที่นี่
--     สิทธิ์: เรียกได้เฉพาะ service_role (watchdog) · ถอนจาก PUBLIC · anon ·
--     authenticated ตามที่ Peat เคาะ 25 ธ.ค.
--
-- ⚠️ กติกา §7.4.1: create or replace ล้าง proconfig ทิ้งทั้งก้อน · ทั้งสองฟังก์ชัน
--    ในไฟล์นี้จึงเขียน set search_path ไว้ในนิยามเอง · ไฟล์นี้ไม่แตะ
--    build_daily_facts / catch_up_daily_facts
-- =====================================================================


-- ---------------------------------------------------------------------
-- (1) ด่านความถูกต้องของข้อมูลราคา — 6 ด่าน
-- ---------------------------------------------------------------------
create or replace function public.data_integrity_report()
 returns table(check_name text, status text, bad_rows bigint, detail text)
 language sql
 stable
 set search_path to 'public', 'pg_temp'
as $function$
  -- 1. nothing empty where a price belongs
  select 'nulls'::text,
         case when count(*) = 0 then 'ok' else 'error' end,
         count(*),
         'rows with a null in open/high/low/close/adj_close/volume'::text
  from public.ohlcv_daily
  where open is null or high is null or low is null
     or close is null or adj_close is null or volume is null

  union all
  -- 2. bars that cannot exist
  select 'impossible_bars',
         case when count(*) = 0 then 'ok' else 'error' end,
         count(*),
         'high < low, or close outside the high-low range'
  from public.ohlcv_daily
  where high < low or close > high or close < low

  union all
  -- 3. the adjustment factor may only fall as time moves forward; a rise means
  --    rows were written with inconsistent factors (a partial backfill)
  select 'adjustment_consistency',
         case when count(*) = 0 then 'ok' else 'error' end,
         count(*),
         'days where close/adj_close rose by more than 0.05% versus the day before'
  from (
    select o.instrument_id, o.date,
           o.close / o.adj_close as r,
           lag(o.close / o.adj_close) over (partition by o.instrument_id order by o.date) as prev
    from public.ohlcv_daily o
    where o.adj_close > 0
  ) f
  where f.prev is not null and f.r > f.prev * 1.0005

  union all
  -- 4. holes inside an instrument's own history, measured against SPY's calendar.
  --    Counted as (instrument, SPY day) pairs with no bar -- never as a difference
  --    of counts, which let an extra bar cancel a missing one (N2, 2026-12-25).
  select 'missing_trading_days',
         case when count(*) = 0 then 'ok' else 'warn' end,
         count(*),
         'SPY trading days with no bar, between an instrument''s first and last bar'
  from (
    select o.instrument_id, min(o.date) as lo, max(o.date) as hi
    from public.ohlcv_daily o
    join public.instruments i on i.id = o.instrument_id
    where i.is_active
    group by o.instrument_id
  ) span
  join public.ohlcv_daily s on s.date between span.lo and span.hi
  join public.instruments si on si.id = s.instrument_id and si.ticker = 'SPY'
  where not exists (select 1 from public.ohlcv_daily h
                    where h.instrument_id = span.instrument_id and h.date = s.date)

  union all
  -- 4b. bars on a day SPY has no bar: a wrong date, a stray row, or a hole in SPY
  --     itself. Used to hide inside negative counts of check 4 (N2, 2026-12-25).
  select 'bars_ahead_of_spy',
         case when count(*) = 0 then 'ok' else 'warn' end,
         count(*),
         'bars of active instruments on a day SPY has no bar'
  from public.ohlcv_daily o
  join public.instruments i on i.id = o.instrument_id
  where i.is_active
    and not exists (select 1 from public.ohlcv_daily a
                    join public.instruments ai on ai.id = a.instrument_id
                    where ai.ticker = 'SPY' and a.date = o.date)

  union all
  -- 5. a zero-volume day in the recent past is a fetch problem, not thin trading
  select 'zero_volume_recent',
         case when count(*) = 0 then 'ok' else 'warn' end,
         count(*),
         'zero-volume days in the last 90 days'
  from public.ohlcv_daily o
  join public.instruments i on i.id = o.instrument_id
  where i.is_active and o.volume = 0 and o.date > current_date - 90

  order by 1;
$function$;


-- ---------------------------------------------------------------------
-- (2) ค่าที่ติดกับฟังก์ชันใน public — ให้ watchdog อ่านผ่าน PostgREST
-- ---------------------------------------------------------------------
-- fn เป็นลายเซ็นแบบ regprocedure เช่น 'build_daily_facts(date,boolean)'
-- (ไม่มีชื่อ schema นำหน้า เพราะ search_path ของฟังก์ชันนี้คือ public)
-- settings เป็น array ว่างเมื่อฟังก์ชันไม่มีค่าติดเลย ไม่ใช่ null
create or replace function public.function_settings()
 returns table(fn text, settings text[])
 language sql
 stable
 set search_path to 'public', 'pg_temp'
as $function$
  select p.oid::regprocedure::text,
         coalesce(p.proconfig, '{}'::text[])
  from pg_catalog.pg_proc p
  join pg_catalog.pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public'
  order by 1;
$function$;

revoke all on function public.function_settings() from public, anon, authenticated;
grant execute on function public.function_settings() to service_role;


-- =====================================================================
-- คำสั่งตรวจหลังรัน (อ่านอย่างเดียว · วางทีละชุดใน SQL Editor)
-- =====================================================================
--
-- (ก) ด่านความถูกต้องต้องได้ 6 แถว และมี bars_ahead_of_spy
--     select * from public.data_integrity_report();
--
-- (ข) สองฟังก์ชันสร้างแผ่นต้องมีทั้งสองค่า → ok สองแถว
--     select fn, settings,
--            case when 'statement_timeout=60s' = any(settings)
--                  and 'search_path=public, pg_temp' = any(settings)
--                 then 'ok' else 'FAIL' end as result
--     from public.function_settings()
--     where fn in ('build_daily_facts(date,boolean)', 'catch_up_daily_facts(integer)');
--
-- (ค) สิทธิ์ของ function_settings: service_role = true · anon/authenticated = false
--     select r, has_function_privilege(r, 'public.function_settings()', 'execute')
--     from unnest(array['service_role','anon','authenticated']) r;
--
-- (ง) data_integrity_report ยังมี search_path ติดอยู่ และสิทธิ์เดิมไม่หาย
--     select proconfig, proacl from pg_proc
--     where oid = 'public.data_integrity_report()'::regprocedure;
--     -- ต้องได้ {"search_path=public, pg_temp"} และ proacl เหมือนก่อนรัน
--
-- (จ) รอบกลางคืนถัดไป (pg_cron 01:00 UTC) integrity_log ต้องได้ 6 แถวต่อวัน
--     select run_at::date, count(*) from public.integrity_log
--     group by 1 order by 1 desc limit 3;
