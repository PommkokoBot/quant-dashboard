-- =====================================================================
-- รอบ B (26 ธ.ค. 2026): เพิ่ม 15 กอง · พันธบัตรและค่าเงินไม่นับใน Breadth
-- วางใน Supabase SQL Editor แล้วกด Run ทั้งไฟล์ · รันซ้ำได้ทั้งไฟล์
-- ⛔ ห้ามรันช่วง 10:45-15:45 น. เวลาไทย (ตัวสร้างแผ่น fact ทำงาน) ไฟล์จะปฏิเสธเอง
-- ⛔ รันไฟล์นี้ก่อน merge โค้ดหน้าเว็บ: หน้าเว็บรุ่นใหม่ขอรายชื่อ bond_fx ตอนล็อกอิน
--    ถ้ายังไม่มีในฐานข้อมูล แท็บ Momentum จะใช้ไม่ได้ทั้งแท็บ
-- =====================================================================
--
-- (1) หมวดใหม่ currency ในกฎของ instruments.category
-- (2) breadth_series: ไม่นับหมวด bond และ currency (มติ 53) · IEF เดิมหลุดด้วย
--     เส้นย้อนหลังบนหน้าเว็บขยับตาม · แผ่น fact ที่ตรึงแล้วไม่เปลี่ยน
-- (3) facts_drift: วันขึ้น XD ของพันธบัตรไม่นับเป็นแผ่นผิด (เหตุผลอยู่ในฟังก์ชัน)
-- (4) universe ใหม่ bond_fx = หมวด bond ทั้งหมด + UUP + FXY
-- (5) เพิ่ม 15 กอง เปิดใช้งานทันที · ยังไม่มีราคาจนกว่าจะรัน daily-fetch รอบถัดไป
--     (fetch_prices.py รุ่นใหม่ดึงประวัติเต็มให้กองที่ยังไม่มีราคาเลย)
--
-- ไม่แตะ build_daily_facts · ไม่ลบแถวใด

begin;

do $$
declare
  -- ใช้ทดสอบในแซนด์บ็อกซ์เท่านั้น (set qd.now_override = '...') · บนเครื่องจริงไม่มีค่านี้
  v_now timestamptz := coalesce(nullif(current_setting('qd.now_override', true), '')::timestamptz, now());
  v_bkk time := (v_now at time zone 'Asia/Bangkok')::time;
begin
  if v_bkk >= time '10:45' and v_bkk < time '15:45' then
    raise exception 'ตอนนี้ % น. (เวลาไทย) อยู่ในช่วง 10:45-15:45 ที่ตัวสร้างแผ่น fact ทำงาน — ยังไม่ได้เปลี่ยนอะไร กรุณารันใหม่หลัง 15:45 น.',
      to_char(v_bkk, 'HH24:MI');
  end if;
end $$;

-- (1) ---------------------------------------------------------------------
alter table public.instruments drop constraint if exists instruments_category_check;
alter table public.instruments add constraint instruments_category_check
  check (category in ('broad_market', 'us_sector', 'thematic', 'commodity', 'thai', 'bond', 'reit', 'currency'));

-- (2) ---------------------------------------------------------------------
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
      -- มติ 53: พันธบัตรขึ้นมักแปลว่าคนหนีความเสี่ยง ดอลลาร์ขึ้นไม่ได้แปลว่าตลาดแข็งแรง
      -- นับรวมแล้ว "กี่ % ยืนเหนือ SMA200" จะแปลไม่ได้ · กฎนี้อยู่ที่นี่ที่เดียว
      and i.category not in ('bond', 'currency')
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

-- (3) ---------------------------------------------------------------------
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
    select i.id, i.ticker, i.category from public.instruments i
    where i.ticker in (select distinct fr.tk from fr)),
  px as (
    select ids.ticker, ids.category, o.date, o.adj_close::float8 as c,
           o.close::float8 as rc,
           lag(o.close::float8) over (partition by o.instrument_id order by o.date) as prc,
           lag(o.adj_close::float8) over (partition by o.instrument_id order by o.date) as pc
    from public.ohlcv_daily o
    join ids on ids.id = o.instrument_id
    where o.date between (select min(s.td) from s) - 20 and (select max(s.td) from s)),
  cmp as (
    -- พันธบัตรจ่ายปันผลทุกเดือนวันเดียวกันทั้งกลุ่ม และ Yahoo ปรับราคาย้อนหลังช้า:
    -- วันขึ้น XD แผ่นจึงได้ผลตอบแทนจากราคา (ยังไม่รวมปันผล) ถ้านับเป็นความเพี้ยน
    -- ด่านจะดังทุกต้นเดือน · เฉพาะหมวด bond จึงยอมให้ตรงกับผลตอบแทนจากราคาได้ด้วย
    -- ราคาที่ผิดจริง (เช่นราคาระหว่างวัน) ไม่ตรงทั้งสองแบบ จึงยังถูกนับ
    -- หมวดอื่นไม่ยอม: EWT วันที่ 15 ธ.ค. 2026 ก็เป็นเรื่องปันผล แต่ผิดไป 9 จุด
    select x.td, x.tk, x.r1,
           case when x.category = 'bond' and abs(x.r1 - x.price_r1) < abs(x.r1 - x.total_r1)
                then x.price_r1 else x.total_r1 end as now_r1
    from (select fr.td, fr.tk, fr.r1, p.category,
                 (p.c / nullif(p.pc, 0) - 1) * 100 as total_r1,
                 (p.rc / nullif(p.prc, 0) - 1) * 100 as price_r1
          from fr join px p on p.ticker = fr.tk and p.date = fr.td
          where p.pc is not null) x),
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

-- (4) ---------------------------------------------------------------------
insert into public.universe_def (universe, label_th, base_category, note)
values ('bond_fx', 'พันธบัตรและค่าเงิน', 'bond', 'หมวด bond ทั้งหมด บวก UUP และ FXY · รอบ B')
on conflict (universe) do nothing;

insert into public.universe_member (universe, ticker, sort_order, note) values
  ('bond_fx', 'UUP', 2001, 'ดอลลาร์สหรัฐ'),
  ('bond_fx', 'FXY', 2002, 'เงินเยน')
on conflict (universe, ticker) do nothing;

-- (5) ---------------------------------------------------------------------
do $$
declare
  v_before int; v_after int; v_added int; v_n int; v_cfg text[];
begin
  select count(*) into v_before from public.instruments_active;

  insert into public.instruments (ticker, name, category, theme, market, is_active)
  select v.ticker, v.name, v.category, v.theme, 'US', true
  from (values
    ('SHY', 'iShares 1-3 Year Treasury Bond ETF', 'bond', 'US Government Bond (Short)'),
    ('TLT', 'iShares 20+ Year Treasury Bond ETF', 'bond', 'US Government Bond (Long)'),
    ('TIP', 'iShares TIPS Bond ETF', 'bond', 'US Inflation-Linked Bond'),
    ('LQD', 'iShares iBoxx $ Investment Grade Corporate Bond ETF', 'bond', 'US Investment Grade Credit'),
    ('HYG', 'iShares iBoxx $ High Yield Corporate Bond ETF', 'bond', 'US High Yield Credit'),
    ('UUP', 'Invesco DB US Dollar Index Bullish Fund', 'currency', 'US Dollar'),
    ('FXY', 'Invesco CurrencyShares Japanese Yen Trust', 'currency', 'Japanese Yen'),
    ('RSP', 'Invesco S&P 500 Equal Weight ETF', 'broad_market', 'US Large Cap Equal Weight'),
    ('USMV', 'iShares MSCI USA Min Vol Factor ETF', 'broad_market', 'US Minimum Volatility'),
    ('IWD', 'iShares Russell 1000 Value ETF', 'broad_market', 'US Large Cap Value'),
    ('IWF', 'iShares Russell 1000 Growth ETF', 'broad_market', 'US Large Cap Growth'),
    ('SCHD', 'Schwab U.S. Dividend Equity ETF', 'broad_market', 'US Dividend'),
    ('EWZ', 'iShares MSCI Brazil ETF', 'broad_market', 'Brazil'),
    ('GDX', 'VanEck Gold Miners ETF', 'thematic', 'Gold Miners'),
    ('KRE', 'SPDR S&P Regional Banking ETF', 'thematic', 'US Regional Banks')
  ) as v(ticker, name, category, theme)
  on conflict (ticker) do nothing;
  get diagnostics v_added = row_count;

  -- ตรวจตัวเองก่อน commit · ไม่ผ่าน = ย้อนทั้งไฟล์
  select count(*) into v_after from public.instruments_active;
  if v_after <> v_before + v_added then
    raise exception 'จำนวนกองที่ใช้งานไม่ตรง: ก่อน % · เพิ่ม % · หลัง %', v_before, v_added, v_after;
  end if;
  if v_added not in (0, 15) then
    raise exception 'เพิ่มได้ % กอง ต้องเป็น 15 (หรือ 0 ถ้าเคยรันแล้ว) — มีบางตัวอยู่ในทะเบียนก่อนแล้ว', v_added;
  end if;
  select count(*) into v_n from public.universe_tickers('asset_class');
  if v_n <> 6 then raise exception 'asset_class เหลือ % ตัว (ต้องเป็น 6)', v_n; end if;
  select count(*) into v_n from public.universe_tickers('bond_fx');
  if v_n <> 8 then raise exception 'bond_fx ได้ % ตัว (ต้องเป็น 8)', v_n; end if;
  for v_cfg in select p.proconfig from pg_proc p
    where p.oid in ('public.breadth_series(integer)'::regprocedure,
                    'public.facts_drift(integer,double precision)'::regprocedure)
  loop
    if v_cfg is null or not ('search_path=public, pg_temp' = any(v_cfg)) then
      raise exception 'search_path ของฟังก์ชันหาย (ได้ %) — ย้อนทั้งไฟล์', v_cfg;
    end if;
  end loop;

  raise notice 'เพิ่ม % กอง (0 = เคยรันแล้ว) · กองที่ใช้งาน % → %', v_added, v_before, v_after;
end $$;

commit;

-- =====================================================================
-- คำสั่งตรวจหลังรัน (รันทีละข้อ · ค่าที่ควรได้อยู่ในวงเล็บ)
-- =====================================================================
-- (ก) จำนวนกองแยกหมวด  (broad_market 22 · bond 6 · currency 2 · thematic 52 · รวม 103)
--   select category, count(*) from public.instruments_active group by 1 order by 1;
-- (ข) รายชื่อพันธบัตรและค่าเงิน  (HYG IEF LQD SHY TIP TLT UUP FXY)
--   select ticker from public.universe_tickers('bond_fx');
-- (ค) Breadth วันล่าสุด  (universe 87 ก่อนดึงราคา · 95 หลังดึงราคา)
--   select * from public.breadth_series(10) order by date desc limit 1;
-- (ง) หลังรัน daily-fetch: กองใหม่มีราคาครบ  (15 แถว ทุกแถว last_bar เท่ากัน)
--   select i.ticker, count(o.*) n, min(o.date) first_bar, max(o.date) last_bar
--   from public.instruments i left join public.ohlcv_daily o on o.instrument_id = i.id
--   where i.ticker in ('SHY','TLT','TIP','LQD','HYG','UUP','FXY','RSP','USMV','IWD','IWF','SCHD','EWZ','GDX','KRE') group by 1 order by 1;
