-- =====================================================================
-- ความผันผวนย้อนวันที่ได้ — แผ่น fact ย้อนหลังต้องมีกลุ่ม risk
-- 2026-12-25 · วางใน Supabase SQL Editor แล้วกด Run ทั้งไฟล์ · รันซ้ำได้ทั้งไฟล์
-- =====================================================================
--
-- ปัญหา: risk_metrics() คำนวณได้เฉพาะบาร์ล่าสุด แผ่นที่สร้างหลังมีข้อมูลวันใหม่กว่า
--   เข้ามาแล้วจึงไม่มีกลุ่ม risk · เจอตอนสร้างแผ่นผิด 6 แผ่นใหม่ในรอบ N1 แล้วบทสรุป
--   11 ธ.ค. (ฉบับซ้อม) เขียนว่าไม่มีตัวเลขความผันผวน · แผ่นที่สร้างช้าเองก็โดนด้วย
--
-- ไฟล์นี้แตะสามฟังก์ชัน · ไม่แตะข้อมูลแถวใด · ไม่สร้างแผ่นใหม่ให้
--   1. risk_metrics_as_of(ids, วันที่)  ใหม่ · สูตรเดิมทุกตัวอักษร ต่างแค่ช่วงวันที่
--   2. risk_metrics(ids)  ลายเซ็นเดิม · เรียกข้อ 1 ต่อ สูตรจึงมีที่เดียว หน้าเว็บไม่ต้องแก้
--      ⛔ ไม่เพิ่มพารามิเตอร์ให้ตัวเดิม: จะได้ฟังก์ชันชื่อซ้ำสองตัวและ PostgREST เลือกไม่ถูก
--   3. build_daily_facts  กลุ่ม risk คำนวณ ณ วันข้อมูลเสมอ · นอกนั้นเหมือนเดิมทุกตัวอักษร
--      (กลุ่ม health ยังเว้นในแผ่นย้อนหลัง เพราะเป็นสถานะ ณ ตอนนั้นที่ย้อนไม่ได้จริง)
--
-- ไฟล์ตรวจตัวเองก่อน commit: ผล risk_metrics ก่อนและหลังต้องเท่ากันทุกกองทุกช่อง และ
-- proconfig ต้องครบ (§7.4.1) · ไม่ผ่าน = ย้อนทั้งไฟล์
-- ทดสอบใน tests/sql/risk_as_of/
-- =====================================================================

begin;

-- 0. จำผลก่อนแก้ไว้เทียบท้ายไฟล์
create temp table _risk_before on commit drop as select * from public.risk_metrics(null);

-- 1. สูตร ณ วันที่ที่ระบุ
CREATE OR REPLACE FUNCTION public.risk_metrics_as_of(p_instrument_ids bigint[], p_as_of date)
 RETURNS TABLE(instrument_id bigint, as_of date, price double precision, atr14 double precision, atr_pct double precision, atr_pctile_1y double precision, hi_52w double precision, lo_52w double precision, pos_52w double precision, pct_from_high double precision, bars integer)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with base as materialized (
    select v.instrument_id, v.date,
           v.adj_high::float8 h, v.adj_low::float8 l, v.adj_close::float8 c,
           lag(v.adj_close::float8) over (partition by v.instrument_id order by v.date) pc,
           row_number() over (partition by v.instrument_id order by v.date desc) rn
    from public.ohlcv_adj v
    join public.instruments i on i.id = v.instrument_id
    where i.is_active
      and (p_instrument_ids is null or v.instrument_id = any(p_instrument_ids))
      and v.date >= coalesce(p_as_of, current_date) - interval '18 months'
      and (p_as_of is null or v.date <= p_as_of)
  ), tr as materialized (
    -- 252 bars for the percentile window + 14 more so the oldest of them has a full ATR
    select instrument_id, date, c, h, l, rn,
           greatest(h - l, abs(h - pc), abs(l - pc)) as true_range
    from base where pc is not null and rn <= 266
  ), atr as materialized (
    select instrument_id, date, c, rn,
           avg(true_range) over (partition by instrument_id order by date rows between 13 preceding and current row) a14,
           count(*)        over (partition by instrument_id order by date rows between 13 preceding and current row) n14
    from tr
  ), cur as materialized (
    select instrument_id, date, c, a14, n14 from atr where rn = 1
  ), pctile as (
    select a.instrument_id,
           avg(case when a.a14 / nullif(a.c, 0) <= cur.a14 / nullif(cur.c, 0) then 1.0 else 0.0 end) pr
    from atr a join cur on cur.instrument_id = a.instrument_id
    where a.n14 = 14 and a.rn <= 252
    group by a.instrument_id
  ), hilo as (
    select instrument_id, max(h) hi, min(l) lo, count(*) n
    from tr where rn <= 252 group by instrument_id
  )
  select cur.instrument_id, cur.date, cur.c,
         case when cur.n14 = 14 then cur.a14 end,
         case when cur.n14 = 14 then 100 * cur.a14 / nullif(cur.c, 0) end,
         case when cur.n14 = 14 then 100 * p.pr::float8 end,
         hl.hi, hl.lo,
         100 * (cur.c - hl.lo) / nullif(hl.hi - hl.lo, 0),
         100 * (cur.c / nullif(hl.hi, 0) - 1),
         hl.n::int
  from cur
  left join pctile p on p.instrument_id = cur.instrument_id
  left join hilo  hl on hl.instrument_id = cur.instrument_id;
$function$;

-- 2. ตัวเดิม: ลายเซ็นเดิม เรียกสูตรข้างบนต่อ
CREATE OR REPLACE FUNCTION public.risk_metrics(p_instrument_ids bigint[] DEFAULT NULL::bigint[])
 RETURNS TABLE(instrument_id bigint, as_of date, price double precision, atr14 double precision, atr_pct double precision, atr_pctile_1y double precision, hi_52w double precision, lo_52w double precision, pos_52w double precision, pct_from_high double precision, bars integer)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- สูตรอยู่ที่ risk_metrics_as_of ที่เดียว · null = บาร์ล่าสุดของแต่ละกอง (พฤติกรรมเดิม)
  select * from public.risk_metrics_as_of(p_instrument_ids, null::date)
$function$;

-- 3. build_daily_facts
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
    and p.proname in ('trailing_returns','volume_anomaly','risk_metrics','risk_metrics_as_of',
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
  -- คำนวณ ณ วันข้อมูลเสมอ แผ่นย้อนหลังจึงมีค่านี้ด้วย (25 ธ.ค. 2026)
  rk as (select x.instrument_id iid, x.atr_pct, x.atr_pctile_1y, x.pos_52w, x.pct_from_high
         from ids, lateral public.risk_metrics_as_of(ids.a, v_td) x),
  rk_g as (
    select jsonb_build_object(
      'source','risk_metrics_as_of(active, trade_date)','unit','pct','available',true,
      'keys',jsonb_build_array('atr_pct','atr_pctile_1y','pos_52w','pct_from_high'),
      'values',(select jsonb_object_agg(i.ticker,
                  jsonb_build_array(r.atr_pct,r.atr_pctile_1y,r.pos_52w,r.pct_from_high))
                from public.instruments_active i join rk r on r.iid=i.id)) g),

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

comment on function public.risk_metrics_as_of(bigint[], date) is
  'ATR และตำแหน่งในกรอบ 1 ปี ณ วันที่ p_as_of (null = บาร์ล่าสุด) · ใช้เฉพาะบาร์ถึงวันนั้น · '
  'สูตรมีที่นี่ที่เดียว risk_metrics() เรียกตัวนี้ต่อ';

-- 4. ตรวจตัวเองก่อน commit
do $$
declare v_diff int; v_fn text;
begin
  select count(*) into v_diff from (
    (select * from _risk_before except select * from public.risk_metrics(null))
    union all
    (select * from public.risk_metrics(null) except select * from _risk_before)) z;
  if v_diff <> 0 then
    raise exception 'risk_metrics ให้ผลต่างจากเดิม % แถว — ย้อนทั้งไฟล์', v_diff;
  end if;
  if not exists (select 1 from pg_proc where oid = 'public.build_daily_facts(date,boolean)'::regprocedure
                 and 'search_path=public, pg_temp' = any(proconfig)
                 and 'statement_timeout=60s' = any(proconfig)) then
    raise exception 'proconfig ของ build_daily_facts ไม่ครบ — ย้อนทั้งไฟล์';
  end if;
end $$;

commit;

-- =====================================================================
-- คำสั่งตรวจหลังรัน
-- =====================================================================
-- (ก) ค่าของวันที่แผ่นถูกอยู่แล้วต้องตรงกับที่ตรึงไว้  (93 · ต่างมากสุดไม่เกิน 0.001)
--   select count(*), max(abs(r.pos_52w - (f.facts->'groups'->'risk'->'values'->i.ticker->>2)::float8))
--   from public.risk_metrics_as_of(null, '2026-12-23') r
--   join public.instruments i on i.id = r.instrument_id
--   join public.daily_facts f on f.trade_date = '2026-12-23';
-- (ข) มี risk_metrics ตัวเดียว ไม่มีชื่อซ้ำ  (1)
--   select count(*) from pg_proc where proname = 'risk_metrics' and pronamespace = 'public'::regnamespace;
