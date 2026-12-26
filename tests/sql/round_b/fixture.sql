-- ฟิกซ์เจอร์ของชุด round_b
-- ฟังก์ชันคือนิยามบน prod ก่อนรันไฟล์นี้ (อ่าน 25 ธ.ค. 2026) · สำเนาใน legacy ไว้เทียบว่าอะไรเปลี่ยน
-- ราคาเป็นของสังเคราะห์ · วันที่อิงวันนี้เพราะ breadth_series อิง current_date
do $$ begin
  if not exists (select 1 from pg_roles where rolname='anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname='authenticated') then create role authenticated nologin; end if;
end $$;
create schema legacy;
create table public.instruments (id bigserial primary key, ticker text unique not null, name text not null, category text not null, theme text, market text not null default 'US', is_active boolean not null default true, created_at timestamptz not null default now(),
  constraint instruments_category_check check (category = any (array['broad_market','us_sector','thematic','commodity','thai','bond','reit'])));
create view public.instruments_active with (security_invoker=true) as select id,ticker,name,category,theme,market,created_at from public.instruments where is_active;
create table public.ohlcv_daily (instrument_id bigint not null references public.instruments(id), date date not null, open numeric, high numeric, low numeric, close numeric, adj_close numeric, volume bigint, primary key(instrument_id,date));
create view public.ohlcv_adj with (security_invoker=true) as select instrument_id,date,open*(adj_close/close) adj_open,high*(adj_close/close) adj_high,low*(adj_close/close) adj_low,adj_close,volume,close raw_close,adj_close/close adj_factor from public.ohlcv_daily o where close>0;
create table public.daily_facts (trade_date date primary key, facts jsonb not null);
create table public.universe_def (universe text primary key, label_th text not null, base_category text, note text);
create table public.universe_member (universe text not null references public.universe_def(universe) on delete cascade, ticker text not null, sort_order int, note text, primary key(universe,ticker));

insert into public.instruments(ticker,name,category,is_active) values
 ('SPY','SPY','broad_market',true),('EFA','EFA','broad_market',true),('EEM','EEM','broad_market',true),
 ('IEF','IEF','bond',true),('VNQ','VNQ','reit',true),('DBC','DBC','commodity',true),('AAA','AAA','thematic',true),('OFF','OFF','thematic',false);
insert into public.universe_def values ('asset_class','ประเภทสินทรัพย์',null,null),('broad_market','ตลาดกว้าง','broad_market',null);
insert into public.universe_member values ('asset_class','SPY',1,null),('asset_class','EFA',2,null),('asset_class','EEM',3,null),('asset_class','IEF',4,null),('asset_class','VNQ',5,null),('asset_class','DBC',6,null),('broad_market','IEF',1,null),('broad_market','VNQ',2,null);
-- IEF ขึ้นตลอด (เหนือ SMA200 เสมอ) กองอื่นลงตลอด: นับหรือไม่นับพันธบัตรจึงให้ Breadth คนละค่าแน่นอน
create function legacy.fill(p_ticker text, p_up boolean) returns void language sql as $$
  insert into public.ohlcv_daily
  select i.id, d, c, c*1.001, c*0.999, c, c, 1000 from public.instruments i,
   lateral (select g::date d, (row_number() over (order by g))::int n from generate_series(current_date-700, current_date-1, interval '1 day') g where extract(isodow from g)<6) x,
   lateral (select round((case when p_up then 100+0.05*n else 200-0.05*n end)::numeric,4) c) p
  where i.ticker = p_ticker $$;
select legacy.fill(ticker, ticker='IEF') from public.instruments;

CREATE OR REPLACE FUNCTION public.universe_tickers(p_universe text)
 RETURNS TABLE(instrument_id bigint, ticker text, sort_order integer)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with d as (select * from public.universe_def where universe = p_universe)
  select i.id, i.ticker, coalesce(m.sort_order, 1000)::int
  from d
  join public.instruments_active i
    on i.category = d.base_category
  left join public.universe_member m
    on m.universe = d.universe and m.ticker = i.ticker
  union
  select i.id, i.ticker, m.sort_order
  from d
  join public.universe_member m on m.universe = d.universe
  join public.instruments_active i on i.ticker = m.ticker
  order by 3, 2;
$function$;

CREATE OR REPLACE FUNCTION public.breadth_series(p_days integer DEFAULT 504)
 RETURNS TABLE(date date, universe integer, new_hi integer, new_lo integer, above_sma200 integer, pct_above_sma200 double precision)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with base as materialized (
    select v.instrument_id, v.date,
           v.adj_high::float8 h, v.adj_low::float8 l, v.adj_close::float8 c
    from public.ohlcv_adj v
    join public.instruments i on i.id = v.instrument_id
    where i.is_active
      and v.date >= current_date - make_interval(days => (p_days + 400))
  ), w as materialized (
    select instrument_id, date, c,
           max(h) over (partition by instrument_id order by date rows between 251 preceding and 1 preceding) hi_prev,
           min(l) over (partition by instrument_id order by date rows between 251 preceding and 1 preceding) lo_prev,
           avg(c) over (partition by instrument_id order by date rows between 199 preceding and current row) sma200,
           count(*) over (partition by instrument_id order by date rows between 251 preceding and current row) n,
           h, l
    from base
  )
  select w.date,
         count(*) filter (where w.n = 252)::int,
         count(*) filter (where w.n = 252 and w.h > w.hi_prev)::int,
         count(*) filter (where w.n = 252 and w.l < w.lo_prev)::int,
         count(*) filter (where w.n = 252 and w.c > w.sma200)::int,
         100.0 * count(*) filter (where w.n = 252 and w.c > w.sma200)
               / nullif(count(*) filter (where w.n = 252), 0)
  from w
  where w.date >= current_date - make_interval(days => p_days)
  group by w.date
  order by w.date;
$function$;

CREATE OR REPLACE FUNCTION legacy.breadth_series(p_days integer DEFAULT 504)
 RETURNS TABLE(date date, universe integer, new_hi integer, new_lo integer, above_sma200 integer, pct_above_sma200 double precision)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with base as materialized (
    select v.instrument_id, v.date,
           v.adj_high::float8 h, v.adj_low::float8 l, v.adj_close::float8 c
    from public.ohlcv_adj v
    join public.instruments i on i.id = v.instrument_id
    where i.is_active
      and v.date >= current_date - make_interval(days => (p_days + 400))
  ), w as materialized (
    select instrument_id, date, c,
           max(h) over (partition by instrument_id order by date rows between 251 preceding and 1 preceding) hi_prev,
           min(l) over (partition by instrument_id order by date rows between 251 preceding and 1 preceding) lo_prev,
           avg(c) over (partition by instrument_id order by date rows between 199 preceding and current row) sma200,
           count(*) over (partition by instrument_id order by date rows between 251 preceding and current row) n,
           h, l
    from base
  )
  select w.date,
         count(*) filter (where w.n = 252)::int,
         count(*) filter (where w.n = 252 and w.h > w.hi_prev)::int,
         count(*) filter (where w.n = 252 and w.l < w.lo_prev)::int,
         count(*) filter (where w.n = 252 and w.c > w.sma200)::int,
         100.0 * count(*) filter (where w.n = 252 and w.c > w.sma200)
               / nullif(count(*) filter (where w.n = 252), 0)
  from w
  where w.date >= current_date - make_interval(days => p_days)
  group by w.date
  order by w.date;
$function$;

create or replace function public.facts_drift(p_sheets integer, p_tol_pp double precision)
returns table(trade_date date, n_compared integer, n_drift integer,
              max_diff_pp double precision, worst_ticker text,
              worst_frozen double precision, worst_now double precision)
language sql
stable
set search_path to 'public', 'pg_temp'
as $fn$
  with s as (
    select f.trade_date as td, f.facts->'groups'->'ret.day'->'values' as v
    from public.daily_facts f
    where f.facts->'groups' ? 'ret.day'
    order by f.trade_date desc
    limit greatest(coalesce(p_sheets, 5), 1)),
  fr as (
    select s.td, e.key as tk, (e.value->>0)::float8 as r1
    from s, jsonb_each(s.v) e
    where jsonb_typeof(e.value->0) = 'number'),
  -- instruments ไม่ใช่ instruments_active: แผ่นเก่ามีกองที่ปิดไปแล้วได้ ยังต้องเทียบ
  ids as (
    select i.id, i.ticker from public.instruments i
    where i.ticker in (select distinct fr.tk from fr)),
  px as (
    select ids.ticker, o.date, o.adj_close::float8 as c,
           lag(o.adj_close::float8) over (partition by o.instrument_id order by o.date) as pc
    from public.ohlcv_daily o
    join ids on ids.id = o.instrument_id
    where o.date between (select min(s.td) from s) - 20 and (select max(s.td) from s)),
  cmp as (
    select fr.td, fr.tk, fr.r1, (p.c / nullif(p.pc, 0) - 1) * 100 as now_r1
    from fr join px p on p.ticker = fr.tk and p.date = fr.td
    where p.pc is not null),
  agg as (
    select cmp.td, count(*) as n,
           count(*) filter (where abs(cmp.r1 - cmp.now_r1) > p_tol_pp) as nd,
           max(abs(cmp.r1 - cmp.now_r1)) as mx
    from cmp group by cmp.td),
  worst as (
    select distinct on (cmp.td) cmp.td, cmp.tk, cmp.r1, cmp.now_r1
    from cmp order by cmp.td, abs(cmp.r1 - cmp.now_r1) desc nulls last, cmp.tk)
  select a.td, a.n::int, a.nd::int, a.mx, w.tk, w.r1, w.now_r1
  from agg a join worst w on w.td = a.td
  order by a.td desc
$fn$;

create or replace function legacy.facts_drift(p_sheets integer, p_tol_pp double precision)
returns table(trade_date date, n_compared integer, n_drift integer,
              max_diff_pp double precision, worst_ticker text,
              worst_frozen double precision, worst_now double precision)
language sql
stable
set search_path to 'public', 'pg_temp'
as $fn$
  with s as (
    select f.trade_date as td, f.facts->'groups'->'ret.day'->'values' as v
    from public.daily_facts f
    where f.facts->'groups' ? 'ret.day'
    order by f.trade_date desc
    limit greatest(coalesce(p_sheets, 5), 1)),
  fr as (
    select s.td, e.key as tk, (e.value->>0)::float8 as r1
    from s, jsonb_each(s.v) e
    where jsonb_typeof(e.value->0) = 'number'),
  -- instruments ไม่ใช่ instruments_active: แผ่นเก่ามีกองที่ปิดไปแล้วได้ ยังต้องเทียบ
  ids as (
    select i.id, i.ticker from public.instruments i
    where i.ticker in (select distinct fr.tk from fr)),
  px as (
    select ids.ticker, o.date, o.adj_close::float8 as c,
           lag(o.adj_close::float8) over (partition by o.instrument_id order by o.date) as pc
    from public.ohlcv_daily o
    join ids on ids.id = o.instrument_id
    where o.date between (select min(s.td) from s) - 20 and (select max(s.td) from s)),
  cmp as (
    select fr.td, fr.tk, fr.r1, (p.c / nullif(p.pc, 0) - 1) * 100 as now_r1
    from fr join px p on p.ticker = fr.tk and p.date = fr.td
    where p.pc is not null),
  agg as (
    select cmp.td, count(*) as n,
           count(*) filter (where abs(cmp.r1 - cmp.now_r1) > p_tol_pp) as nd,
           max(abs(cmp.r1 - cmp.now_r1)) as mx
    from cmp group by cmp.td),
  worst as (
    select distinct on (cmp.td) cmp.td, cmp.tk, cmp.r1, cmp.now_r1
    from cmp order by cmp.td, abs(cmp.r1 - cmp.now_r1) desc nulls last, cmp.tk)
  select a.td, a.n::int, a.nd::int, a.mx, w.tk, w.r1, w.now_r1
  from agg a join worst w on w.td = a.td
  order by a.td desc
$fn$;
grant execute on function public.breadth_series(integer) to anon, authenticated;
-- ไฟล์ส่งมอบปฏิเสธช่วง 10:45-15:45 น. เวลาไทย · ตรึงนาฬิกาไว้ที่ 20:00 น. ไม่งั้น CI จะแดงตามเวลาที่รัน
do $$ begin execute format('alter database %I set qd.now_override = %L', current_database(), '2026-12-26 20:00+07'); end $$;
