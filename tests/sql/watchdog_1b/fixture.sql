-- ฟิกซ์เจอร์ของชุด watchdog_1b — จำลองสิ่งที่ sql/2026-12-25_watchdog_1b.sql แตะ
--
-- สกีมาของ instruments / ohlcv_daily อ่านจาก information_schema ของ prod 24 ธ.ค. 2026
-- (คอลัมน์และ nullability ตรงกัน · ไม่ได้จำลอง default ของ created_at ทุกตัว)
do $$ begin
  if not exists (select 1 from pg_roles where rolname='anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname='authenticated') then create role authenticated nologin; end if;
  if not exists (select 1 from pg_roles where rolname='service_role') then create role service_role nologin bypassrls; end if;
end $$;
grant usage on schema public to anon, authenticated, service_role;

create table public.instruments (
  id         bigint generated always as identity primary key,
  ticker     text not null unique,
  name       text not null,
  category   text not null,
  theme      text,
  market     text not null,
  is_active  boolean not null default true,
  created_at timestamptz not null default now()
);

create table public.ohlcv_daily (
  instrument_id bigint not null references public.instruments(id),
  date          date not null,
  open          numeric,
  high          numeric,
  low           numeric,
  close         numeric,
  adj_close     numeric,
  volume        bigint,
  created_at    timestamptz not null default now(),
  primary key (instrument_id, date)
);

grant all on all tables in schema public to anon, authenticated, service_role;

-- ---------------------------------------------------------------------
-- นิยามเดิมของ prod ทุกตัวอักษร (pg_get_functiondef · 24 ธ.ค. 2026)
-- ติดตั้งสองที่:
--   public.data_integrity_report()     — สิ่งที่ไฟล์ส่งมอบจะเขียนทับ
--   legacy.data_integrity_report_v1()  — เก็บไว้ให้เทสต์พิสูจน์ว่าข้อมูลทดสอบ
--                                         ทำให้นิยามเดิมขึ้น ok ปลอมได้จริง (N2)
-- ---------------------------------------------------------------------
create schema legacy;

CREATE OR REPLACE FUNCTION public.data_integrity_report()
 RETURNS TABLE(check_name text, status text, bad_rows bigint, detail text)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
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
  -- 4. holes inside an instrument's own history, measured against SPY's calendar
  select 'missing_trading_days',
         case when coalesce(sum(miss), 0) = 0 then 'ok' else 'warn' end,
         coalesce(sum(miss), 0),
         'trading days absent between an instrument''s first and last bar'
  from (
    select (select count(*) from public.ohlcv_daily s
             join public.instruments si on si.id = s.instrument_id
            where si.ticker = 'SPY' and s.date between min(o.date) and max(o.date))
           - count(*) as miss
    from public.ohlcv_daily o
    join public.instruments i on i.id = o.instrument_id
    where i.is_active
    group by o.instrument_id
  ) h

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

-- สำเนาเดิมใน legacy · สร้างจาก pg_get_functiondef ของตัวใน public เพื่อไม่ต้องพิมพ์ซ้ำ
do $$
declare d text;
begin
  d := pg_get_functiondef('public.data_integrity_report()'::regprocedure);
  d := replace(d, 'FUNCTION public.data_integrity_report()', 'FUNCTION legacy.data_integrity_report_v1()');
  execute d;
end $$;

-- ---------------------------------------------------------------------
-- ฟังก์ชันสร้างแผ่น fact สองตัว — สตับให้มีลายเซ็นและ proconfig เหมือน prod
-- (ตัวเนื้อไม่สำคัญ · สิ่งที่เทสต์ดูคือค่าที่ติดกับฟังก์ชัน)
-- ---------------------------------------------------------------------
create function public.build_daily_facts(p_date date, p_force boolean default false)
 returns integer language plpgsql
 set search_path to 'public', 'pg_temp'
 set statement_timeout to '60s'
as $$ begin return 0; end $$;

create function public.catch_up_daily_facts(p_days integer default 10)
 returns integer language plpgsql
 set search_path to 'public', 'pg_temp'
 set statement_timeout to '60s'
as $$ begin return 0; end $$;

-- ฟังก์ชันที่ไม่มีค่าติดเลย — ให้เทสต์ดูว่า settings เป็น array ว่าง ไม่ใช่ null
create function public.no_settings_fn() returns integer language sql as $$ select 1 $$;

-- ฟังก์ชันนอก public — ต้องไม่โผล่ใน function_settings()
create function legacy.outside_fn() returns integer language sql
 set statement_timeout to '1s' as $$ select 1 $$;

-- สิทธิ์ของ prod: ทุกฟังก์ชันให้ PUBLIC + anon + authenticated + service_role EXECUTE
grant execute on all functions in schema public to anon, authenticated, service_role;
