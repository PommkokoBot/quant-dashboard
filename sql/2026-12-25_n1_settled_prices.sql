-- =====================================================================
-- รอบ N1 — ราคาที่ยังไม่นิ่งต้องไม่เข้าแผ่น fact
-- 2026-12-25 · วางใน Supabase SQL Editor แล้วกด Run ทั้งไฟล์ · รันซ้ำได้ทั้งไฟล์
-- =====================================================================
--
-- ปัญหา: แผ่น fact ผิด 6 แผ่น (30 พ.ย. · 8 · 9 · 11 · 14 · 15 ธ.ค. 2026)
--   5 แผ่นแรก: คิวของ GitHub ช้าจนรอบดึงราคาชนช่วงตลาดสหรัฐฯ เปิด Yahoo ส่งราคา
--   ระหว่างวันมา · ประตูเวลาของ build_daily_facts ปฏิเสธรอบนั้นถูกต้อง แต่ pg_cron
--   มาสร้างแผ่นเช้าวันถัดไปจากราคาชุดเดิม เพราะประตูดูแค่นาฬิกา ไม่ได้ดูว่าราคา
--   ถูกดึงตอนไหน · แผ่นที่ 6 ดึงหลังตลาดปิด 3 ชม. แต่ยังผิด (สาเหตุยังพิสูจน์ไม่ได้)
--   วัดซ้ำ 25 ธ.ค. ด้วยการเทียบ ret.day ที่ตรึงในแผ่นกับราคาในฐานปัจจุบัน
--
-- ไฟล์นี้ทำหกอย่าง · ไม่ลบแถวใด ไม่แก้ข้อมูลราคาเดิม
--
-- (1) ohlcv_daily.fetched_at — เวลาที่แถวนั้นถูกดึงจาก Yahoo ครั้งล่าสุด
--     แถวเก่าเป็น null (ไม่รู้) · fetch_prices.py รุ่นใหม่ใส่ให้ทุกแถวที่เขียน
--     ⚠️ created_at ใช้แทนไม่ได้ เพราะ upsert ไม่แตะคอลัมน์นั้นตอนเขียนทับ
--
-- (2) price_settle_time(D) — ราคาของวัน D "นิ่ง" เมื่อถูกดึงหลัง
--     16:00 น. นิวยอร์กของวัน D + 6 ชม. (รองรับ DST เอง)
--     ⚠️ กติกาเดียวกันนี้อยู่ใน scripts/fetch_prices.py ด้วย (ตัวดึงไม่เขียนบาร์ที่ยัง
--        ไม่นิ่ง) · tests/test_n1_settle.py ตรวจว่าสองที่ตรงกัน · ดู lessons.md ข้อ 5
--
-- (3) prices_settled(D) — บาร์ของวัน D ในกองที่เปิดใช้ (นับแบบเดียวกับ
--     coverage_report: close ไม่เป็น null) ถูกดึงหลังเวลานิ่งครบทุกแถวหรือยัง
--     ครบทุกแถว ไม่ใช่ 98% — ราคาที่ไม่นิ่งแถวเดียวก็ทำให้แผ่นผิดได้
--     แถว fetched_at = null นับว่ายังไม่นิ่ง
--
-- (4) build_daily_facts — เพิ่มด่าน "ราคายังไม่นิ่ง" หลังด่านความครบ
--     นอกนั้นเหมือนนิยามบน prod (อ่าน 25 ธ.ค. ผ่าน pg_get_functiondef) ทุกตัวอักษร
--     ยกเว้น: ตัวแปร 2 ตัว · ด่าน 1 ก้อน · ชื่อฟังก์ชันใหม่ 2 ชื่อในรายการ lineage
--     (นิยามเดิมเก็บไว้ทุกตัวอักษรใน tests/sql/n1_settle/fixture.sql)
--     ⚠️ create or replace ล้าง proconfig ถ้าไม่ใส่ SET (กติกา §7.4.1) — ใส่ไว้ครบ
--        และส่วนที่ 6 ตรวจซ้ำ ถ้าหายจะ raise แล้วย้อนทั้งไฟล์
--
-- (5) daily_facts_revision + trigger — เก็บสำเนาแผ่นเดิมทุกครั้งก่อนถูกเขียนทับหรือลบ
--     แบบเดียวกับ daily_brief_revision · จำเป็นก่อนสร้าง 6 แผ่นใหม่ด้วย p_force
--     ไม่งั้นหลักฐานของแผ่นที่ผิดจะหายไปกับการเขียนทับ
--     RLS: SELECT ให้ authenticated เท่านั้น · ไม่มี policy ให้เขียน
--
-- (6) facts_drift(p_sheets, p_tol_pp) — คำนวณแผ่นล่าสุดใหม่จากราคาปัจจุบัน แล้วนับกองที่ต่าง
--     ให้ watchdog เรียกทุกเช้า (ด่าน facts_drift) · จับแผ่นผิดได้แม้สาเหตุเป็นแบบที่ยังไม่รู้จัก
--
-- คำสั่งที่ "ดูน่ากลัว" ในไฟล์นี้มีตัวเดียว:
--   drop trigger if exists trg_archive_daily_facts — ของไฟล์นี้เอง สร้างคืนทันที
--   ในบรรทัดถัดไป (create trigger ไม่มี or replace)
--
-- ⚠️ ลำดับการปล่อย: รันไฟล์นี้ก่อน แล้ว merge PR ของ N1 ก่อนรอบ daily-fetch ถัดไป
--    · ถ้า merge ก่อนรันไฟล์ fetch_prices.py รุ่นใหม่จะเขียนคอลัมน์ที่ยังไม่มี → พัง
--    · ถ้ารันไฟล์แล้วรอบ daily-fetch รุ่นเก่าวิ่งก่อน merge แถวใหม่จะไม่มี fetched_at
--      ด่านจะไม่ยอมสร้างแผ่นวันนั้น (ปฏิเสธตามการออกแบบ ไม่ใช่พัง) จนกว่ารอบที่ใช้
--      โค้ดใหม่จะดึงซ้ำ · ซึ่งรอบปกติดึงย้อน 10 วันอยู่แล้ว
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1. ohlcv_daily.fetched_at
-- ---------------------------------------------------------------------
alter table public.ohlcv_daily add column if not exists fetched_at timestamptz;

comment on column public.ohlcv_daily.fetched_at is
  'เวลาที่แถวนี้ถูกดึงจาก Yahoo ครั้งล่าสุด (fetch_prices.py ใส่ทุกครั้งที่เขียน) · '
  'null = แถวก่อนรอบ N1 (25 ธ.ค. 2026) ไม่รู้เวลา · ใช้โดย prices_settled()';

-- ---------------------------------------------------------------------
-- 2. price_settle_time(D)
-- ---------------------------------------------------------------------
create or replace function public.price_settle_time(p_date date)
returns timestamptz
language sql
stable
set search_path to 'public', 'pg_temp'
as $fn$
  -- 16:00 น. ตามเวลานิวยอร์กของวัน D แล้วบวก 6 ชม.
  -- ⚠️ ค่าคู่เดียวกันอยู่ใน scripts/fetch_prices.py (SETTLE_*) — แก้ต้องแก้ทั้งสองที่
  select ((p_date + time '16:00') at time zone 'America/New_York') + interval '6 hours'
$fn$;

comment on function public.price_settle_time(date) is
  'เวลาที่ราคาปิดของวัน D ถือว่านิ่ง = 16:00 นิวยอร์ก + 6 ชม. · รอบ N1 · '
  'กติกาเดียวกับ SETTLE_* ใน scripts/fetch_prices.py';

-- ---------------------------------------------------------------------
-- 3. prices_settled(D)
-- ---------------------------------------------------------------------
create or replace function public.prices_settled(p_date date)
returns table(is_settled boolean, n_bars integer, n_settled integer,
              settle_at timestamptz, reason text)
language plpgsql
stable
set search_path to 'public', 'pg_temp'
as $fn$
begin
  settle_at := public.price_settle_time(p_date);

  -- นับแบบเดียวกับ coverage_report: กองที่เปิดใช้ · close ไม่เป็น null
  select count(*)::int,
         count(*) filter (where o.fetched_at >= public.price_settle_time(p_date))::int
    into n_bars, n_settled
  from public.ohlcv_daily o
  join public.instruments_active i on i.id = o.instrument_id
  where o.date = p_date
    and o.close is not null;

  is_settled := n_bars > 0 and n_settled = n_bars;
  reason := case
    when n_bars = 0 then 'ไม่มีราคาของวันนั้น'
    else 'นิ่งแล้ว ' || n_settled || '/' || n_bars || ' กอง · ต้องถูกดึงหลัง '
         || to_char(settle_at at time zone 'UTC', 'YYYY-MM-DD HH24:MI') || ' UTC'
  end;
  return next;
end
$fn$;

comment on function public.prices_settled(date) is
  'บาร์ของวัน D ในกองที่เปิดใช้ ถูกดึงหลัง price_settle_time(D) ครบทุกแถวหรือยัง · '
  'fetched_at null = ยังไม่นิ่ง · ด่านของ build_daily_facts (รอบ N1)';

-- ---------------------------------------------------------------------
-- 4. build_daily_facts — นิยามเดิมบน prod + ด่านราคานิ่ง
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.build_daily_facts(p_trade_date date DEFAULT NULL::date, p_force boolean DEFAULT false)
 RETURNS TABLE(trade_date date, created boolean, n_groups integer, reason text)
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
 SET statement_timeout TO '60s'
AS $function$
declare
  c_version constant text := 'v2';
  v_td      date;
  v_gate    timestamptz;
  v_exists  boolean;
  v_facts   jsonb;
  v_maxd    date;
  v_current boolean;   -- วันนี้เป็นวันล่าสุดของชุดข้อมูลหรือไม่
  v_brdays  int;
  v_meta    jsonb;
  v_lineage jsonb;
  v_cov_ok  boolean;  -- รอบ B1
  v_cov_why text;     -- รอบ B1
  v_set_ok  boolean;  -- N1
  v_set_why text;     -- N1
  v_n       int;
begin
  v_td := coalesce(p_trade_date, (select max(o.date) from public.ohlcv_daily o));
  if v_td is null then
    trade_date := null; created := false; n_groups := 0;
    reason := 'ไม่มีข้อมูลราคาเลย'; return next; return;
  end if;

  -- ประตูเวลา: fact ของวัน D สร้างได้ตั้งแต่ 00:00 UTC ของวัน D+1
  -- = หลังตลาดสหรัฐฯ ปิดอย่างน้อย 3 ชม. ทั้งปี โดยไม่ต้องจัดการ DST
  v_gate := ((v_td + 1)::timestamp) at time zone 'UTC';
  if not p_force and now() < v_gate then
    trade_date := v_td; created := false; n_groups := 0;
    reason := 'ยังไม่ถึงเวลา — สร้างได้ตั้งแต่ ' || to_char(v_gate,'YYYY-MM-DD HH24:MI UTC');
    return next; return;
  end if;

  -- ด่านความครบ (รอบ B1 · 13 พ.ย. 2026)
  -- "ครบไหม" เป็นคำถามคนละข้อกับ "ถูกไหม" — ด่านความถูกต้อง 5 ด่านตรวจความสอดคล้อง
  -- ภายใน จึงไม่มีทางจับกรณี 10 พ.ย. ได้ (15/24 = 62.5% สอดคล้องสมบูรณ์ในตัวมันเอง)
  -- วางไว้ก่อนการเช็ค v_exists โดยตั้งใจ: p_force จึงทับแผ่นที่ดีอยู่แล้ว
  -- ด้วยข้อมูลที่ไม่ครบไม่ได้
  select c.is_complete, c.reason into v_cov_ok, v_cov_why
  from public.coverage_report(v_td) c;
  if not coalesce(v_cov_ok, false) then
    trade_date := v_td; created := false; n_groups := 0;
    reason := 'ข้อมูลไม่ครบ · ' || coalesce(v_cov_why, '(ไม่ทราบสาเหตุ)') ||
              ' — ยังไม่สร้างแผ่น รอรอบถัดไป';
    return next; return;
  end if;

  -- ด่านราคานิ่ง (N1 · 25 ธ.ค. 2026)
  -- ประตูเวลาข้างบนดูแค่ "ตอนนี้กี่โมง" ไม่ได้ดูว่าราคาของวันนั้นถูกดึงมาตอนไหน ·
  -- วันที่คิวของ GitHub ช้าจนชนช่วงตลาดเปิด ราคาระหว่างวันลงฐานไปก่อน แล้ว pg_cron
  -- มาสร้างแผ่นจากราคาชุดนั้นเช้าวันถัดไป (แผ่นผิด 6 แผ่น 30 พ.ย.-15 ธ.ค. 2026)
  -- ด่านนี้ถามข้อมูลแทนนาฬิกา: บาร์ของวัน D ทุกแถวต้องถูกดึงหลัง price_settle_time(D)
  -- วางหลังด่านความครบและก่อนเช็ค v_exists เหตุผลเดียวกัน: p_force ข้ามไม่ได้
  select s.is_settled, s.reason into v_set_ok, v_set_why
  from public.prices_settled(v_td) s;
  if not coalesce(v_set_ok, false) then
    trade_date := v_td; created := false; n_groups := 0;
    reason := 'ราคายังไม่นิ่ง · ' || coalesce(v_set_why, '(ไม่ทราบสาเหตุ)') ||
              ' — ยังไม่สร้างแผ่น รอรอบถัดไป';
    return next; return;
  end if;

  v_maxd    := (select max(o.date) from public.ohlcv_daily o);
  v_current := (v_td = v_maxd);
  v_brdays  := (v_maxd - v_td) + 40;

  select exists(select 1 from public.daily_facts f where f.trade_date = v_td) into v_exists;
  if v_exists and not p_force then
    trade_date := v_td; created := false;
    n_groups := (select count(*)::int from public.daily_facts f, jsonb_each(f.facts->'groups') where f.trade_date=v_td);
    reason := 'มีอยู่แล้ว ไม่ทับของเก่า'; return next; return;
  end if;

  -- ลายเซ็นของสูตรที่ใช้สร้าง: ถ้ามีใครแก้ฟังก์ชันในฐานข้อมูลโดยไม่อัปไฟล์ ลายเซ็นจะเปลี่ยนและเห็นได้จากข้อมูล
  select jsonb_object_agg(p.proname, substr(md5(pg_get_functiondef(p.oid)),1,12))
    into v_lineage
  from pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where n.nspname='public'
    and p.proname in ('trailing_returns','volume_anomaly','risk_metrics',
                      'breadth_series','pair_spreads','period_end_closes',
                      'period_volume_series','compute_classification',
                      'seasonal_stats','seasonal_baseline','seasonal_block',
                      'universe_tickers','coverage_report',
                      'prices_settled','price_settle_time');

  with ids as (select array_agg(id) a from public.instruments_active),

  -- ---------- ผลตอบแทน 1/5/21 วัน ----------
  ret as (
    select x.instrument_id iid, x.lookback lb, x.return_pct v
    from ids, lateral public.trailing_returns(ids.a,'day',array[1,5,21],false,null,v_td) x),
  ret_g as (
    select jsonb_build_object(
      'source','trailing_returns(active,''day'',[1,5,21], as_of=trade_date)','unit','pct','keys',jsonb_build_array(1,5,21),
      'values',(select jsonb_object_agg(i.ticker, k.arr) from public.instruments_active i
                join lateral (select jsonb_agg(r.v order by r.lb) arr from ret r where r.iid=i.id) k on true)) g),

  -- ---------- ปริมาณซื้อขาย ----------
  vol as (select x.instrument_id iid, x.z_score z, x.rvol rv
          from ids, lateral public.volume_anomaly(ids.a,'day',20,false,null,v_td) x),
  vol_g as (
    select jsonb_build_object(
      'source','volume_anomaly(active,''day'',20, as_of=trade_date)','unit','z=sigma(log) · rvol=x',
      'keys',jsonb_build_array('z','rvol'),
      'values',(select jsonb_object_agg(i.ticker, jsonb_build_array(v.z, v.rv))
                from public.instruments_active i join vol v on v.iid=i.id)) g),

  -- ---------- ผลตอบแทนรายสัปดาห์ (รอบ B2a) ----------
  -- บทสรุปเป็นรายสัปดาห์ แต่ก่อนหน้านี้แผ่นมีแต่งวดรายวัน ทุกประโยคที่พูดถึง
  -- สัปดาห์จึงไม่มี fact รองรับ · จำกัดขอบเขตวันที่ไว้ 560 วันเพราะไม่จำกัดแล้ว
  -- สแกนประวัติทั้ง 33 ปีทุกครั้ง (บทเรียน 4 พ.ย. · เร็วขึ้น 8 เท่าเมื่อจำกัด)
  retw as (
    select x.instrument_id iid, x.lookback lb, x.return_pct v
    from ids, lateral public.trailing_returns(ids.a,'week',array[1,4,13],false,(v_td - 560),v_td) x),
  retw_g as (
    select jsonb_build_object(
      'source','trailing_returns(active,''week'',[1,4,13], as_of=trade_date)','unit','pct',
      'keys',jsonb_build_array(1,4,13),
      'week_start',(date_trunc('week', v_td)::date),
      'days_in_week',(select count(distinct o.date) from public.ohlcv_daily o
                      where o.date between date_trunc('week', v_td)::date and v_td),
      'note','งวดสัปดาห์ของแผ่นวันศุกร์คือสัปดาห์ที่จบแล้ว · แผ่นของวันกลางสัปดาห์จะเป็นงวดที่ยังไม่จบ ดู days_in_week',
      'values',(select jsonb_object_agg(i.ticker, k.arr) from public.instruments_active i
                join lateral (select jsonb_agg(r.v order by r.lb) arr from retw r where r.iid=i.id) k on true)) g),

  -- ---------- ปริมาณซื้อขายรายสัปดาห์ (รอบ B2a) ----------
  volw as (select x.instrument_id iid, x.z_score z, x.rvol rv
           from ids, lateral public.volume_anomaly(ids.a,'week',20,false,(v_td - 560),v_td) x),
  volw_g as (
    select jsonb_build_object(
      'source','volume_anomaly(active,''week'',20, as_of=trade_date)','unit','z=sigma(log) · rvol=x',
      'keys',jsonb_build_array('z','rvol'),
      'values',(select jsonb_object_agg(i.ticker, jsonb_build_array(v.z, v.rv))
                from public.instruments_active i join volw v on v.iid=i.id)) g),

  -- ---------- รายชื่อสอง universe ที่เดิมอยู่ใน app.js เท่านั้น ----------
  uac as (select t.ticker from public.universe_tickers('asset_class') t),
  ubm as (select t.ticker from public.universe_tickers('broad_market') t),

  -- ---------- ความเสี่ยง/ตำแหน่งราคา ----------
  rk as (select x.instrument_id iid, x.atr_pct, x.atr_pctile_1y, x.pos_52w, x.pct_from_high
         from ids, lateral public.risk_metrics(
           case when v_current then ids.a else array[-1]::bigint[] end) x),
  rk_g as (
    select case when not v_current then jsonb_build_object(
      'source','risk_metrics(active)','available',false,
      'reason','risk_metrics คำนวณ ณ วันล่าสุดเสมอ ไม่มีพารามิเตอร์วันที่ จึงไม่ใส่ในแผ่นย้อนหลัง เพื่อไม่ให้ค่าของวันนี้ถูกประทับเป็นค่าของวันในอดีต')
    else jsonb_build_object(
      'source','risk_metrics(active)','unit','pct','available',true,
      'keys',jsonb_build_array('atr_pct','atr_pctile_1y','pos_52w','pct_from_high'),
      'values',(select jsonb_object_agg(i.ticker,
                  jsonb_build_array(r.atr_pct,r.atr_pctile_1y,r.pos_52w,r.pct_from_high))
                from public.instruments_active i join rk r on r.iid=i.id)) end g),

  -- ---------- breadth ----------
  br as (select *, row_number() over (order by date desc) rn
         from public.breadth_series(v_brdays) where date <= v_td),
  br_g as (
    select jsonb_build_object(
      'source','breadth_series(ครอบถึง trade_date) · หยิบแถวของ trade_date ไม่ใช่แถวล่าสุด',
      'note','ไม่ใช่ market breadth ของตลาด เป็นสัดส่วนในลิสต์ที่เราเลือกเอง 93 กอง (thematic 54) เทียบกับแหล่งอื่นโดยตรงไม่ได้',
      'today', (select jsonb_build_object('date',date,'universe',universe,'above',above_sma200,
                  'pct',pct_above_sma200,'new_hi',new_hi,'new_lo',new_lo) from br where rn=1),
      'prior_21d', (select jsonb_build_object('date',date,'universe',universe,'above',above_sma200,
                  'pct',pct_above_sma200) from br where rn=22)) g),

  -- ---------- กลุ่ม beta ----------
  bk as (
    select c.bucket, i.ticker, r.lb, r.v
    from public.instrument_classification c
    join public.instruments_active i on i.id=c.instrument_id
    join ret r on r.iid=c.instrument_id
    where c.as_of_quarter = (select max(as_of_quarter) from public.instrument_classification)),
  bk_g as (
    select jsonb_build_object(
      'source','instrument_classification (ไตรมาสล่าสุด) + trailing_returns',
      'as_of_quarter',(select max(as_of_quarter) from public.instrument_classification),
      'unit','pct',
      'buckets',(select jsonb_object_agg(bucket, jsonb_build_object(
          'n',n,'members',members,'avg_1d',a1,'avg_21d',a21))
        from (select bucket, count(distinct ticker)::int n,
                     jsonb_agg(distinct ticker) members,
                     avg(v) filter (where lb=1)  a1,
                     avg(v) filter (where lb=21) a21
              from bk group by bucket) q)) g),

  -- ---------- ส่วนต่างคู่ ----------
  pr_g as (
    select jsonb_build_object(
      'source','pair_spreads(trade_date)','unit','pct_points',
      'values',(select jsonb_object_agg(code, jsonb_build_object(
          'label',label_th,'spread',spread_pct,'pctile_3y',pctile,
          'n_days',n_days,'window_start',window_start,'note',note))
        from public.pair_spreads(v_td))) g),

  -- ---------- อันดับ ----------
  rnk as (
    select i.ticker, i.category, r.v
    from ret r join public.instruments_active i on i.id=r.iid where r.lb=21 and r.v is not null),
  rnk_g as (
    select jsonb_build_object(
      'source','trailing_returns 21d · เรียงจากมากไปน้อย','unit','pct','n',5,
      'all_top',(select jsonb_agg(jsonb_build_array(ticker,v)) from (select * from rnk order by v desc limit 5) a),
      'all_bottom',(select jsonb_agg(jsonb_build_array(ticker,v)) from (select * from rnk order by v asc limit 5) a),
      'thematic_top',(select jsonb_agg(jsonb_build_array(ticker,v)) from (select * from rnk where category='thematic' order by v desc limit 5) a),
      'thematic_bottom',(select jsonb_agg(jsonb_build_array(ticker,v)) from (select * from rnk where category='thematic' order by v asc limit 5) a),
      'us_sector_ranked',(select jsonb_agg(jsonb_build_array(ticker,v) order by v desc) from rnk where category='us_sector'),
      'asset_class_ranked',(select jsonb_agg(jsonb_build_array(r.ticker,r.v) order by r.v desc)
                            from rnk r join uac u on u.ticker=r.ticker),
      'broad_market_ranked',(select jsonb_agg(jsonb_build_array(r.ticker,r.v) order by r.v desc)
                             from rnk r join ubm u on u.ticker=r.ticker)) g),

  -- ---------- ปฏิทินข้างหน้า 14 วัน ----------
  ev_g as (
    select jsonb_build_object(
      'source','market_events_between(null, trade_date, trade_date+14)','window_days',14,
      'items',coalesce((select jsonb_agg(jsonb_build_object(
          'type',event_type,'date',event_date,'market_date',market_date,'name',coalesce(name_th,name_en,event_name))
          order by event_date)
        from public.market_events_between(null, v_td, v_td + 14) where status='approved'),'[]'::jsonb)) g),

  -- ---------- มหภาคที่ประกาศช่วงที่ผ่านมา ----------
  mc as (
    select series_id, date, value,
           lag(value) over (partition by series_id order by date) prev_value,
           lag(date)  over (partition by series_id order by date) prev_date,
           row_number() over (partition by series_id order by date desc) rn
    from public.macro_series where date >= v_td - 400),
  mc_g as (
    select jsonb_build_object(
      'source','macro_series (ค่าใหม่ภายใน 35 วันก่อนวันข้อมูล)',
      'items',coalesce((select jsonb_object_agg(series_id, jsonb_build_object(
          'date',date,'value',value,'prev_date',prev_date,'prev_value',prev_value))
        from mc where rn=1 and date >= v_td - 35),'{}'::jsonb)) g),

  -- ---------- สถิติฤดูกาล (รอบ B2a) ----------
  seas_g as (select public.seasonal_block(v_td) g),

  -- ---------- สถานะข้อมูล ----------
  hl_g as (
    select case when not v_current then jsonb_build_object(
      'source','data_as_of() · data_health_overview() · integrity_log','available',false,
      'reason','สถานะความสดและความถูกต้องเป็นค่า ณ ปัจจุบัน ย้อนหลังไม่ได้')
    else jsonb_build_object(
      'source','data_as_of() · data_health_overview() · integrity_log','available',true,
      'data_as_of',(select public.data_as_of()),
      'health',(select public.data_health_overview()),
      'integrity_last',(select jsonb_build_object('run_on',max(l.run_at)::date,
          'errors',count(*) filter (where l.status='error'),
          'warnings',count(*) filter (where l.status='warn'))
        from public.integrity_log l
        where l.run_at = (select max(run_at) from public.integrity_log))) end g)

  select jsonb_build_object(
    'ret.day',(select g from ret_g), 'vol.day',(select g from vol_g),
    'ret.week',(select g from retw_g), 'vol.week',(select g from volw_g),
    'seasonal',(select g from seas_g),
    'risk',(select g from rk_g),     'breadth',(select g from br_g),
    'beta',(select g from bk_g),     'pair',(select g from pr_g),
    'rank',(select g from rnk_g),    'events',(select g from ev_g),
    'macro',(select g from mc_g),    'health',(select g from hl_g))
  into v_facts;

  v_meta := jsonb_build_object(
    'trade_date', v_td,
    'generated_at', now(),
    'facts_version', c_version,
    'universe_n', (select count(*) from public.instruments_active),
    'source', case when v_current then 'live' else 'backfilled' end,
    'data_max_date', v_maxd,
    'lineage', v_lineage,
    'disclaimer', 'ตัวเลขชุดนี้เป็นค่า ณ เวลาที่สร้าง · ราคาย้อนหลังอาจถูกปรับภายหลังจากปันผลหรือการแตกพาร์ ' ||
                  'ตัวเลขในฉบับเก่าจึงอาจไม่ตรงกับที่แดชบอร์ดแสดงในภายหลัง');

  v_n := (select count(*) from jsonb_each(v_facts));

  -- ไม่ใช้ on conflict เพราะ trade_date เป็นทั้งชื่อคอลัมน์และตัวแปร out ของฟังก์ชัน
  -- Postgres จะฟ้องว่ากำกวม · เช็ค v_exists ไปแล้วข้างบน จึงแยกสองทางตรง ๆ ได้
  if v_exists then
    update public.daily_facts
       set facts = jsonb_build_object('meta',v_meta,'groups',v_facts),
           facts_version = c_version, generated_at = now()
     where public.daily_facts.trade_date = v_td;
  else
    insert into public.daily_facts (trade_date, facts, facts_version)
    values (v_td, jsonb_build_object('meta',v_meta,'groups',v_facts), c_version);
  end if;

  trade_date := v_td; created := true; n_groups := v_n;
  reason := case when v_exists then 'สร้างทับตามคำสั่ง p_force' else 'สร้างใหม่' end;
  return next;
end
$function$;

-- ---------------------------------------------------------------------
-- 5. daily_facts_revision + trigger
-- ---------------------------------------------------------------------
create table if not exists public.daily_facts_revision (
  id              bigint generated always as identity primary key,
  trade_date      date        not null,
  facts           jsonb       not null,
  facts_version   text        not null,
  generated_at    timestamptz not null,   -- เวลาที่ "แผ่นนั้น" เกิด
  archived_at     timestamptz not null default now(),  -- เวลาที่ถูกเก็บเข้าคลัง
  archived_reason text        not null check (archived_reason in ('update','delete'))
);
-- ⛔ ตั้งใจไม่มี FK กลับไป daily_facts เหตุผลเดียวกับ daily_brief_revision:
--    วันที่แผ่นถูกลบ คลังต้องอยู่ต่อ ไม่ใช่ถูก cascade ทิ้ง

comment on table public.daily_facts_revision is
  'สำเนาของ daily_facts ทุกครั้งก่อนถูกเขียนทับหรือลบ · เขียนโดย trigger '
  'trg_archive_daily_facts เท่านั้น · รอบ N1 (25 ธ.ค. 2026) · ไม่ backfill';

create index if not exists daily_facts_revision_by_date
  on public.daily_facts_revision (trade_date, archived_at);

create or replace function public.archive_daily_facts()
returns trigger
language plpgsql
set search_path to 'public', 'pg_temp'
as $fn$
begin
  -- update ที่เนื้อแผ่นไม่เปลี่ยน ไม่ต้องเก็บสำเนา (generated_at เปลี่ยนอย่างเดียวไม่นับ)
  if tg_op = 'UPDATE'
     and old.facts         is not distinct from new.facts
     and old.facts_version is not distinct from new.facts_version
  then
    return new;
  end if;

  insert into public.daily_facts_revision (
    trade_date, facts, facts_version, generated_at, archived_reason)
  values (
    old.trade_date, old.facts, old.facts_version, old.generated_at, lower(tg_op));

  if tg_op = 'DELETE' then
    return old;
  end if;
  return new;
end
$fn$;

drop trigger if exists trg_archive_daily_facts on public.daily_facts;
create trigger trg_archive_daily_facts
  before update or delete on public.daily_facts
  for each row execute function public.archive_daily_facts();

alter table public.daily_facts_revision enable row level security;

do $$
begin
  if not exists (select 1 from pg_policies
                 where schemaname = 'public'
                   and tablename  = 'daily_facts_revision'
                   and policyname = 'daily_facts_revision_select') then
    create policy daily_facts_revision_select
      on public.daily_facts_revision
      for select to authenticated using (true);
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 5b. facts_drift — ตาข่ายจับแผ่นผิดย้อนหลัง (ให้ watchdog เรียกทุกเช้า)
-- ---------------------------------------------------------------------
-- คำนวณผลตอบแทน 1 วันของแผ่นล่าสุด p_sheets แผ่นใหม่จากราคาในฐานตอนนี้
-- แล้วนับว่ากี่กองต่างจากค่าที่ตรึงในแผ่นเกิน p_tol_pp จุด
-- ราคาในฐานถูกแก้เองทุกรอบ (ดึงย้อน 10 วัน) แผ่นที่สร้างจากราคาที่ยังไม่นิ่ง
-- จึงโผล่เป็นส่วนต่างภายในวันสองวัน · จับได้ทั้งแบบที่ด่านราคานิ่งรู้จัก และ
-- แบบที่ยังไม่รู้จัก (เช่นแผ่น 15 ธ.ค. ที่ดึงหลังตลาดปิด 3 ชม. แล้วยังผิด)
-- ⚠️ ไม่มีค่าปริยายของ p_tol_pp โดยตั้งใจ — เกณฑ์อยู่ใน scripts/watchdog.py ที่เดียว
-- สูตร adj_close(D)/adj_close(บาร์ก่อนหน้า) − 1 ให้ค่าเท่ากับ trailing_returns(...'day',[1])
-- (วัดบน prod 25 ธ.ค.: 6,632 จาก 7,068 คู่ต่าง ≤ 0.05 จุด · ที่เกินอยู่ใน 6 แผ่นที่ผิดจริง
--  ยกเว้น IEF วันขึ้น XD ซึ่งผิดทีละกอง) · trailing_returns ช้าเกินจะเรียก 5 ครั้ง
--  ผ่าน PostgREST (5.5 วินาทีต่อวัน เทียบเพดาน 8 วินาที) · สูตรนี้ใช้ราว 0.2 วินาที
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

comment on function public.facts_drift(integer, double precision) is
  'เทียบ ret.day 1 วันของแผ่นล่าสุด p_sheets แผ่นกับราคาปัจจุบัน · นับกองที่ต่างเกิน p_tol_pp จุด · '
  'watchdog เรียกทุกเช้า (ด่าน facts_drift) · รอบ N1';

-- ---------------------------------------------------------------------
-- 6. ตรวจตัวเองก่อน commit — ไม่ผ่าน = ย้อนทั้งไฟล์
-- ---------------------------------------------------------------------
do $$
declare v_cfg text[];
begin
  select p.proconfig into v_cfg from pg_proc p
  where p.oid = 'public.build_daily_facts(date,boolean)'::regprocedure;
  if v_cfg is null
     or not ('search_path=public, pg_temp' = any(v_cfg))
     or not ('statement_timeout=60s' = any(v_cfg)) then
    raise exception 'proconfig ของ build_daily_facts ไม่ครบ (ได้ %) — ย้อนทั้งไฟล์', v_cfg;
  end if;
  if not exists (select 1 from pg_trigger
                 where tgname = 'trg_archive_daily_facts'
                   and tgrelid = 'public.daily_facts'::regclass) then
    raise exception 'ไม่มี trigger trg_archive_daily_facts — ย้อนทั้งไฟล์';
  end if;
  if to_regprocedure('public.facts_drift(integer,double precision)') is null then
    raise exception 'ไม่มีฟังก์ชัน facts_drift — ย้อนทั้งไฟล์';
  end if;
  if not exists (select 1 from information_schema.columns
                 where table_schema = 'public' and table_name = 'ohlcv_daily'
                   and column_name = 'fetched_at') then
    raise exception 'ไม่มีคอลัมน์ ohlcv_daily.fetched_at — ย้อนทั้งไฟล์';
  end if;
end $$;

commit;

-- =====================================================================
-- คำสั่งตรวจหลังรัน (รันทีละข้อ · ค่าที่ควรได้อยู่ในวงเล็บ)
-- =====================================================================
-- (ก) เพดานยังติดกับฟังก์ชัน  (ทั้งสองแถว ok)
--   select p.oid::regprocedure::text fn,
--          case when 'statement_timeout=60s' = any(p.proconfig)
--                and 'search_path=public, pg_temp' = any(p.proconfig) then 'ok' else 'FAIL' end
--   from pg_proc p
--   where p.oid in ('public.build_daily_facts(date,boolean)'::regprocedure,
--                   'public.catch_up_daily_facts(integer)'::regprocedure);
--
-- (ข) เวลานิ่งของ 11 ธ.ค. 2026  (2026-12-12 03:00:00+00 · ฤดูหนาว)
--     และของ 15 ก.ค. 2026        (2026-07-16 02:00:00+00 · ฤดูร้อน DST)
--   select public.price_settle_time('2026-12-11'), public.price_settle_time('2026-07-15');
--
-- (ค) วันล่าสุดยังไม่นิ่งจนกว่ารอบที่ใช้โค้ดใหม่จะดึงซ้ำ  (ตอนนี้ is_settled = false
--     เพราะ fetched_at ยังเป็น null ทั้งหมด · หลังรอบดึงใหม่ต้องเป็น true)
--   select * from public.prices_settled((select max(date) from public.ohlcv_daily));
--
-- (ง) แผ่นที่มีอยู่แล้วไม่ถูกแตะ  (76 · คลังว่าง 0)
--   select (select count(*) from public.daily_facts) แผ่น,
--          (select count(*) from public.daily_facts_revision) คลัง;
--
-- (ฉ) ตาข่ายจับแผ่นผิด — 5 แผ่นล่าสุด (16-23 ธ.ค.) ต้องได้ n_drift ไม่เกิน 2 ทุกแถว
--     และถ้าขยายเป็น 30 แผ่น ต้องเห็น 6 แผ่นที่ผิด (n_drift ≥ 3): 30 พ.ย. · 8 · 9 · 11 · 14 · 15 ธ.ค.
--   select * from public.facts_drift(5, 0.05);
--   select trade_date, n_drift, round(max_diff_pp::numeric,2) from public.facts_drift(30, 0.05) where n_drift >= 3;
--
-- (จ) ด่านใหม่ทำงานจริง — แผ่นที่มีอยู่แล้วถูกถามซ้ำ ต้องได้ "ราคายังไม่นิ่ง ..."
--     (ไม่เขียนอะไร เพราะด่านปฏิเสธก่อนถึงการเขียน)
--   select * from public.build_daily_facts('2026-12-23', false);
