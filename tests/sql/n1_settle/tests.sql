\set ON_ERROR_STOP on
\pset tuples_only on
\pset format unaligned

-- =====================================================================
-- ชุด n1_settle · ทดสอบ sql/2026-12-25_n1_settled_prices.sql
-- T1-T6   คอลัมน์ fetched_at · price_settle_time · prices_settled
-- T7-T12  ด่าน "ราคายังไม่นิ่ง" ใน build_daily_facts และ catch_up_daily_facts
-- T13     proconfig ไม่หาย
-- T14-T15 คลัง daily_facts_revision · trigger · RLS
-- =====================================================================

create or replace function pg_temp.ok(p_label text) returns void language plpgsql as $$
begin raise notice '[ok] %', p_label; end $$;

-- `is not true` ไม่ใช่ `not p_cond` — เงื่อนไขที่ได้ null ต้องแดง ไม่ใช่เงียบ
create or replace function pg_temp.want(p_cond boolean, p_msg text)
returns void language plpgsql as $$
begin
  if p_cond is not true then raise exception '❌ %', p_msg; end if;
end $$;

-- ปฏิทินทดสอบ: วันทำการ 1-11 ธ.ค. 2025 · กอง 5 ตัวที่เปิดใช้ + 1 ตัวที่ปิด
create or replace function pg_temp.days() returns date[] language sql as $$
  select array_agg(d::date order by d)
  from generate_series('2025-12-01'::date, '2025-12-11'::date, '1 day') d
  where extract(isodow from d) < 6;
$$;

create or replace function pg_temp.reset_all() returns void language plpgsql as $$
begin
  delete from public.daily_facts;          -- trigger จะเก็บเข้าคลัง จึงล้างคลังตามหลัง
  delete from public.daily_facts_revision;
  delete from public.ohlcv_daily;
  delete from public.instruments;
  insert into public.instruments (ticker, name, category, is_active) values
    ('SPY','SPY','broad_market',true), ('AAA','AAA','thematic',true),
    ('BBB','BBB','thematic',true), ('CCC','CCC','commodity',true),
    ('DDD','DDD','bond',true), ('OFF','OFF','thematic',false);
  insert into public.ohlcv_daily (instrument_id, date, open, high, low, close, adj_close, volume)
  select i.id, d, 100, 101, 99, 100, 100, 1000
  from public.instruments i, unnest(pg_temp.days()) d;
end $$;

-- ประทับเวลาดึงให้ทุกบาร์ของวันหนึ่ง
create or replace function pg_temp.stamp(p_date date, p_at timestamptz) returns void language sql as $$
  update public.ohlcv_daily set fetched_at = p_at where date = p_date;
$$;

create or replace function pg_temp.sheet(p_date date) returns void language sql as $$
  insert into public.daily_facts (trade_date, facts, facts_version)
  values (p_date, '{"meta":{},"groups":{"x":1}}', 'v2');
$$;

-- ---------------------------------------------------------------------
do $$
begin
  perform pg_temp.reset_all();
  perform pg_temp.want(
    (select is_nullable = 'YES' and data_type = 'timestamp with time zone'
       from information_schema.columns
      where table_schema='public' and table_name='ohlcv_daily' and column_name='fetched_at'),
    'ohlcv_daily.fetched_at ต้องเป็น timestamptz ที่ว่างได้');
  perform pg_temp.want((select count(*) from public.ohlcv_daily where fetched_at is not null) = 0,
    'แถวเดิมต้องเป็น null (ไม่เดาเวลาให้)');
  perform pg_temp.ok('T1 fetched_at เพิ่มแล้ว แถวเดิมเป็น null');
end $$;

do $$
begin
  perform pg_temp.want(public.price_settle_time('2025-12-11') = '2025-12-12 03:00+00',
    'ฤดูหนาว: 16:00 EST + 6 ชม. = 03:00 UTC วันถัดไป');
  perform pg_temp.want(public.price_settle_time('2025-07-15') = '2025-07-16 02:00+00',
    'ฤดูร้อน: 16:00 EDT + 6 ชม. = 02:00 UTC วันถัดไป');
  -- วันเปลี่ยนเวลา (อาทิตย์ 2 พ.ย. 2025 กลับเป็น EST) — วันศุกร์ก่อนหน้ายังเป็น EDT
  perform pg_temp.want(public.price_settle_time('2025-10-31') = '2025-11-01 02:00+00',
    'ศุกร์ 31 ต.ค. 2025 ยังเป็น EDT');
  perform pg_temp.want(public.price_settle_time('2025-11-03') = '2025-11-04 03:00+00',
    'จันทร์ 3 พ.ย. 2025 เป็น EST แล้ว');
  perform pg_temp.ok('T2 price_settle_time ถูกทั้งสองฤดูและรอบวันเปลี่ยนเวลา');
end $$;

do $$
declare r record;
begin
  perform pg_temp.reset_all();
  select * into r from public.prices_settled('2025-12-11');
  perform pg_temp.want(r.is_settled = false and r.n_bars = 5 and r.n_settled = 0,
    format('fetched_at null ทั้งหมด ต้องไม่นิ่ง 0/5 (ได้ %s %s/%s)', r.is_settled, r.n_settled, r.n_bars));
  perform pg_temp.want(r.reason like 'นิ่งแล้ว 0/5 กอง · ต้องถูกดึงหลัง 2025-12-12 03:00 UTC',
    'reason ต้องบอกจำนวนและเวลาที่ต้องรอ: ' || r.reason);
  perform pg_temp.ok('T3 ไม่มีเวลาดึง = ยังไม่นิ่ง');
end $$;

do $$
declare r record; v_s timestamptz := public.price_settle_time('2025-12-11');
begin
  perform pg_temp.reset_all();
  perform pg_temp.stamp('2025-12-11', v_s + interval '8 hours');
  select * into r from public.prices_settled('2025-12-11');
  perform pg_temp.want(r.is_settled and r.n_settled = 5, 'ดึงหลังเวลานิ่งครบทุกแถว ต้องนิ่ง');

  -- แถวเดียวที่ดึงก่อนเวลานิ่งหนึ่งนาที ต้องทำให้ทั้งวันไม่นิ่ง
  update public.ohlcv_daily set fetched_at = v_s - interval '1 minute'
   where date = '2025-12-11' and instrument_id = (select id from public.instruments where ticker='AAA');
  select * into r from public.prices_settled('2025-12-11');
  perform pg_temp.want(not r.is_settled and r.n_settled = 4 and r.n_bars = 5,
    format('ไม่นิ่ง 1 แถว ต้องได้ 4/5 ไม่นิ่ง (ได้ %s %s/%s)', r.is_settled, r.n_settled, r.n_bars));

  -- ตรงเวลานิ่งพอดี นับว่านิ่ง (>=)
  update public.ohlcv_daily set fetched_at = v_s
   where date = '2025-12-11' and instrument_id = (select id from public.instruments where ticker='AAA');
  select * into r from public.prices_settled('2025-12-11');
  perform pg_temp.want(r.is_settled, 'ดึงตรงเวลานิ่งพอดี ต้องนับว่านิ่ง');
  perform pg_temp.ok('T4 ต้องนิ่งครบทุกแถว · แถวเดียวที่ไม่นิ่งก็ไม่ผ่าน · ขอบ >=');
end $$;

-- ขนาดใกล้ของจริง: 1 แถวไม่นิ่งจาก 100 กอง (99%) — ต้องยังไม่ผ่าน
-- (เกณฑ์ 98% แบบด่านความครบจะปล่อยผ่านตรงนี้ ซึ่งเป็นสิ่งที่ตั้งใจไม่ทำ)
do $$
declare r record; v_s timestamptz := public.price_settle_time('2025-12-11');
begin
  perform pg_temp.reset_all();
  insert into public.instruments (ticker, name, category)
  select 'X' || g, 'X' || g, 'thematic' from generate_series(1, 95) g;
  insert into public.ohlcv_daily (instrument_id, date, open, high, low, close, adj_close, volume, fetched_at)
  select id, '2025-12-11', 100, 101, 99, 100, 100, 1000, v_s + interval '8 hours'
  from public.instruments where ticker like 'X%';
  perform pg_temp.stamp('2025-12-11', v_s + interval '8 hours');
  update public.ohlcv_daily set fetched_at = v_s - interval '1 minute'
   where date = '2025-12-11' and instrument_id = (select id from public.instruments where ticker='AAA');
  select * into r from public.prices_settled('2025-12-11');
  perform pg_temp.want(not r.is_settled and r.n_bars = 100 and r.n_settled = 99,
    format('99/100 ต้องยังไม่นิ่ง (ได้ %s %s/%s)', r.is_settled, r.n_settled, r.n_bars));
  perform pg_temp.ok('T4b 99 จาก 100 กองก็ยังไม่ผ่าน (ไม่ใช่เกณฑ์ 98%)');
end $$;

do $$
declare r record; v_s timestamptz := public.price_settle_time('2025-12-11');
begin
  perform pg_temp.reset_all();
  perform pg_temp.stamp('2025-12-11', v_s + interval '8 hours');
  -- กองที่ปิดใช้ ดึงตอนตลาดเปิด → ไม่นับ
  update public.ohlcv_daily set fetched_at = v_s - interval '10 hours'
   where date = '2025-12-11' and instrument_id = (select id from public.instruments where ticker='OFF');
  -- บาร์ที่ close เป็น null (coverage_report ไม่นับว่ามีราคา) → ไม่นับเช่นกัน
  update public.ohlcv_daily set close = null, fetched_at = null
   where date = '2025-12-11' and instrument_id = (select id from public.instruments where ticker='DDD');
  select * into r from public.prices_settled('2025-12-11');
  perform pg_temp.want(r.is_settled and r.n_bars = 4,
    format('นับเฉพาะกองที่เปิดใช้และมี close (ได้ %s %s/%s)', r.is_settled, r.n_settled, r.n_bars));
  perform pg_temp.ok('T5 นับแบบเดียวกับ coverage_report: เฉพาะกองที่เปิดใช้ · close ไม่ null');
end $$;

do $$
declare r record;
begin
  perform pg_temp.reset_all();
  select * into r from public.prices_settled('2025-12-13');   -- วันเสาร์ ไม่มีบาร์
  perform pg_temp.want(not r.is_settled and r.n_bars = 0 and r.reason = 'ไม่มีราคาของวันนั้น',
    'วันที่ไม่มีบาร์ ต้องไม่นิ่ง และบอกเหตุผล');
  perform pg_temp.ok('T6 วันที่ไม่มีราคา = ไม่นิ่ง');
end $$;

-- ---------------------------------------------------------------------
-- ด่านใน build_daily_facts
-- (ทุกเคสหยุดก่อนถึงส่วนคำนวณ จึงไม่ต้องจำลองฟังก์ชันอีกสิบกว่าตัว ·
--  เคส "ผ่านด่าน" ยืนยันด้วยการไปถึงด่านถัดไป "มีอยู่แล้ว ไม่ทับของเก่า")
-- ---------------------------------------------------------------------
do $$
declare r record; v_s timestamptz := public.price_settle_time('2025-12-11');
begin
  perform pg_temp.reset_all();
  perform pg_temp.stamp(d, public.price_settle_time(d) + interval '8 hours') from unnest(pg_temp.days()) d;
  -- วันสุดท้ายดึงตอนตลาดเปิด (แบบ 8 ธ.ค. 2026: 15:06 UTC)
  perform pg_temp.stamp('2025-12-11', '2025-12-11 15:06+00');
  select * into r from public.build_daily_facts('2025-12-11', false);
  perform pg_temp.want(not r.created and r.reason like 'ราคายังไม่นิ่ง · นิ่งแล้ว 0/5 กอง%— ยังไม่สร้างแผ่น รอรอบถัดไป',
    'ราคาระหว่างวัน ต้องถูกปฏิเสธด้วยเหตุผล "ราคายังไม่นิ่ง": ' || coalesce(r.reason,'(null)'));
  perform pg_temp.want((select count(*) from public.daily_facts) = 0, 'ต้องไม่เขียนแผ่น');
  perform pg_temp.ok('T7 ราคาระหว่างวัน → ไม่สร้างแผ่น');
end $$;

do $$
declare r record; v_before jsonb;
begin
  perform pg_temp.reset_all();
  perform pg_temp.stamp(d, public.price_settle_time(d) + interval '8 hours') from unnest(pg_temp.days()) d;
  perform pg_temp.stamp('2025-12-11', '2025-12-11 15:06+00');
  perform pg_temp.sheet('2025-12-11');
  v_before := (select facts from public.daily_facts where trade_date = '2025-12-11');
  select * into r from public.build_daily_facts('2025-12-11', true);
  perform pg_temp.want(not r.created and r.reason like 'ราคายังไม่นิ่ง%',
    'p_force ต้องข้ามด่านราคานิ่งไม่ได้: ' || coalesce(r.reason,'(null)'));
  perform pg_temp.want((select facts from public.daily_facts where trade_date = '2025-12-11') = v_before,
    'แผ่นเดิมต้องไม่ถูกแตะ');
  perform pg_temp.want((select count(*) from public.daily_facts_revision) = 0, 'คลังต้องว่าง');
  perform pg_temp.ok('T8 p_force ข้ามด่านไม่ได้ และไม่แตะแผ่นเดิม');
end $$;

do $$
declare r record;
begin
  perform pg_temp.reset_all();
  perform pg_temp.stamp(d, public.price_settle_time(d) + interval '8 hours') from unnest(pg_temp.days()) d;
  perform pg_temp.sheet('2025-12-11');
  select * into r from public.build_daily_facts('2025-12-11', false);
  perform pg_temp.want(r.reason = 'มีอยู่แล้ว ไม่ทับของเก่า',
    'ราคานิ่งแล้วต้องผ่านด่านไปถึงเช็คแผ่นซ้ำ: ' || coalesce(r.reason,'(null)'));
  perform pg_temp.ok('T9 ราคานิ่งแล้ว → ผ่านด่าน');
end $$;

do $$
declare r record;
begin
  perform pg_temp.reset_all();
  -- วันสุดท้ายมีราคาแค่ 1/5 กอง และยังไม่นิ่ง → ต้องได้เหตุผลของด่านความครบ (ด่านแรก)
  delete from public.ohlcv_daily where date = '2025-12-11'
     and instrument_id in (select id from public.instruments where ticker in ('AAA','BBB','CCC','DDD'));
  select * into r from public.build_daily_facts('2025-12-11', false);
  perform pg_temp.want(r.reason like 'ข้อมูลไม่ครบ%',
    'ด่านความครบต้องมาก่อนด่านราคานิ่ง: ' || coalesce(r.reason,'(null)'));
  perform pg_temp.ok('T10 ลำดับด่าน: ความครบ → ราคานิ่ง');
end $$;

do $$
declare r record;
begin
  perform pg_temp.reset_all();
  perform pg_temp.stamp('2025-12-11', '2025-12-11 15:06+00');
  perform pg_temp.sheet('2025-12-11');
  -- ของเดิมก่อน N1 ไม่เห็นปัญหาเลย: ผ่านไปถึงเช็คแผ่นซ้ำ (= จะสร้างแผ่นจากราคาระหว่างวัน)
  select * into r from legacy.build_daily_facts_v2('2025-12-11', false);
  perform pg_temp.want(r.reason = 'มีอยู่แล้ว ไม่ทับของเก่า',
    'นิยามเดิมต้องผ่านด่านทั้งที่ราคาไม่นิ่ง (ยืนยันว่าเทสต์นี้วัดบั๊กจริง): ' || coalesce(r.reason,'(null)'));
  perform pg_temp.ok('T11 ยืนยันบั๊ก: นิยามเดิมปล่อยราคาระหว่างวันผ่าน');
end $$;

do $$
declare r record;
begin
  perform pg_temp.reset_all();
  perform pg_temp.stamp(d, public.price_settle_time(d) + interval '8 hours') from unnest(pg_temp.days()) d;
  perform pg_temp.stamp('2025-12-11', '2025-12-11 15:06+00');
  -- ทุกวันมีแผ่นแล้ว ยกเว้นวันสุดท้าย → catch_up แตะวันเดียว
  perform pg_temp.sheet(d) from unnest(pg_temp.days()) d where d < '2025-12-11';
  select * into r from public.catch_up_daily_facts(10);
  perform pg_temp.want(r.trade_date = '2025-12-11' and not r.created and r.reason like 'ราคายังไม่นิ่ง%',
    'pg_cron (catch_up) ต้องโดนด่านเดียวกัน: ' || coalesce(r.reason,'(null)'));
  perform pg_temp.ok('T12 catch_up_daily_facts โดนด่านเดียวกัน (ทางที่ทำให้เกิดแผ่นผิดทั้ง 5 แผ่น)');
end $$;

do $$
declare v_cfg text[];
begin
  select proconfig into v_cfg from pg_proc where oid = 'public.build_daily_facts(date,boolean)'::regprocedure;
  perform pg_temp.want('search_path=public, pg_temp' = any(v_cfg) and 'statement_timeout=60s' = any(v_cfg),
    format('proconfig ต้องครบสองค่า (ได้ %s)', v_cfg));
  select proconfig into v_cfg from pg_proc where oid = 'public.catch_up_daily_facts(integer)'::regprocedure;
  perform pg_temp.want('statement_timeout=60s' = any(v_cfg), 'catch_up ต้องไม่ถูกแตะ');
  perform pg_temp.ok('T13 proconfig ของ build_daily_facts ยังครบ (§7.4.1)');
end $$;

-- ---------------------------------------------------------------------
-- คลัง
-- ---------------------------------------------------------------------
do $$
declare r record;
begin
  perform pg_temp.reset_all();
  perform pg_temp.sheet('2025-12-10');
  update public.daily_facts set facts = '{"meta":{},"groups":{"x":2}}' where trade_date = '2025-12-10';
  select * into r from public.daily_facts_revision;
  perform pg_temp.want((select count(*) from public.daily_facts_revision) = 1
      and r.facts = '{"meta":{},"groups":{"x":1}}' and r.archived_reason = 'update'
      and r.trade_date = '2025-12-10' and r.facts_version = 'v2',
    'เขียนทับแล้วต้องได้สำเนาฉบับเดิม 1 แถว');

  -- แตะแค่ generated_at → ไม่เก็บซ้ำ
  update public.daily_facts set generated_at = now() + interval '1 hour' where trade_date = '2025-12-10';
  perform pg_temp.want((select count(*) from public.daily_facts_revision) = 1,
    'update ที่เนื้อแผ่นไม่เปลี่ยน ต้องไม่เก็บสำเนา');

  -- เปลี่ยนแค่ facts_version → เก็บ
  update public.daily_facts set facts_version = 'v3' where trade_date = '2025-12-10';
  perform pg_temp.want((select count(*) from public.daily_facts_revision) = 2,
    'เปลี่ยน facts_version ต้องเก็บสำเนา');

  delete from public.daily_facts where trade_date = '2025-12-10';
  perform pg_temp.want((select count(*) from public.daily_facts_revision where archived_reason = 'delete') = 1,
    'ลบแล้วต้องได้สำเนา reason = delete');
  perform pg_temp.ok('T14 trigger เก็บสำเนาก่อนเขียนทับ/ลบ · ไม่เก็บซ้ำเมื่อเนื้อไม่เปลี่ยน');
end $$;

do $$
declare v_n int; v_denied boolean := false;
begin
  perform pg_temp.want((select relrowsecurity from pg_class where oid = 'public.daily_facts_revision'::regclass),
    'คลังต้องเปิด RLS');
  perform pg_temp.want((select count(*) from pg_policies where tablename = 'daily_facts_revision') = 1
      and (select cmd from pg_policies where tablename = 'daily_facts_revision') = 'SELECT'
      and (select roles from pg_policies where tablename = 'daily_facts_revision') = '{authenticated}',
    'policy ต้องมีตัวเดียว: SELECT ให้ authenticated');

  insert into public.daily_facts_revision (trade_date, facts, facts_version, generated_at, archived_reason)
  values ('2025-12-01', '{}', 'v2', now(), 'update');

  set local role anon;
  select count(*) into v_n from public.daily_facts_revision;
  reset role;
  perform pg_temp.want(v_n = 0, 'anon ต้องมองไม่เห็นคลัง');

  set local role authenticated;
  select count(*) into v_n from public.daily_facts_revision;
  begin
    insert into public.daily_facts_revision (trade_date, facts, facts_version, generated_at, archived_reason)
    values ('2025-12-02', '{}', 'v2', now(), 'update');
  exception when insufficient_privilege then v_denied := true;
  end;
  reset role;
  perform pg_temp.want(v_n >= 1, 'authenticated ต้องอ่านคลังได้');
  perform pg_temp.want(v_denied, 'authenticated ต้องเขียนคลังเองไม่ได้');
  perform pg_temp.ok('T15 RLS ของคลัง: อ่านได้เฉพาะ authenticated · ไม่มีใครเขียนตรงได้');
end $$;

-- ---------------------------------------------------------------------
-- facts_drift
-- ---------------------------------------------------------------------
-- แผ่นจำลอง: ret.day ของแต่ละกอง = ผลตอบแทนจริงจากราคาในฐาน (ตรงกัน)
create or replace function pg_temp.true_sheet(p_date date) returns void language sql as $$
  insert into public.daily_facts (trade_date, facts, facts_version)
  select p_date,
         jsonb_build_object('meta', '{}'::jsonb, 'groups', jsonb_build_object('ret.day',
           jsonb_build_object('values', jsonb_object_agg(x.ticker, jsonb_build_array(x.r, 0, 0))))),
         'v2'
  from (select i.ticker, (o.adj_close / p.adj_close - 1) * 100 as r
          from public.ohlcv_daily o
          join public.instruments i on i.id = o.instrument_id
          join lateral (select p2.adj_close from public.ohlcv_daily p2
                         where p2.instrument_id = o.instrument_id and p2.date < o.date
                         order by p2.date desc limit 1) p on true
         where o.date = p_date) x;
$$;

-- ราคาที่ขยับทุกวัน (ไม่ใช่ 100 ทุกวัน ไม่งั้นผลตอบแทนเป็น 0 หมดและแยกอะไรไม่ออก)
create or replace function pg_temp.wiggle() returns void language sql as $$
  update public.ohlcv_daily o
     set adj_close = 100 + (o.instrument_id % 7) + extract(day from o.date)::int * 0.37,
         close     = 100 + (o.instrument_id % 7) + extract(day from o.date)::int * 0.37;
$$;

do $$
declare r record;
begin
  perform pg_temp.reset_all();
  perform pg_temp.wiggle();
  perform pg_temp.true_sheet(d) from unnest(pg_temp.days()) d where d > '2025-12-01';
  select * into r from public.facts_drift(3, 0.05) limit 1;
  perform pg_temp.want((select count(*) from public.facts_drift(3, 0.05)) = 3,
    'ต้องคืนเท่าจำนวนแผ่นที่ขอ (3)');
  perform pg_temp.want(r.trade_date = '2025-12-11', 'เรียงจากแผ่นล่าสุด');
  perform pg_temp.want((select max(n_drift) from public.facts_drift(3, 0.05)) = 0
      and (select min(n_compared) from public.facts_drift(3, 0.05)) = 6,
    'แผ่นที่ตรงกับราคา ต้อง n_drift 0 และเทียบครบ 6 กอง (รวมกองที่ปิดใช้)');
  perform pg_temp.ok('T16 แผ่นที่ถูก → ไม่มีส่วนต่าง · เทียบรวมกองที่ปิดใช้แล้ว');
end $$;

do $$
declare r record;
begin
  perform pg_temp.reset_all();
  perform pg_temp.wiggle();
  perform pg_temp.true_sheet(d) from unnest(pg_temp.days()) d where d > '2025-12-01';
  -- หลังสร้างแผ่น ราคาของวันที่ 10 ถูกแก้ (= แผ่นนั้นถูกสร้างจากราคาที่ยังไม่นิ่ง)
  update public.ohlcv_daily set adj_close = adj_close * 1.02
   where date = '2025-12-10'
     and instrument_id in (select id from public.instruments where ticker in ('AAA','BBB','CCC'));
  select * into r from public.facts_drift(5, 0.05) where trade_date = '2025-12-10';
  perform pg_temp.want(r.n_drift = 3, format('ต้องเห็น 3 กองที่ต่าง (ได้ %s)', r.n_drift));
  perform pg_temp.want(r.max_diff_pp between 1.9 and 2.1, format('ส่วนต่างราว 2 จุด (ได้ %s)', r.max_diff_pp));
  perform pg_temp.want(r.worst_ticker in ('AAA','BBB','CCC') and abs(r.worst_now - r.worst_frozen) > 1.9,
    'ต้องบอกกองที่ต่างมากสุดพร้อมค่าทั้งสองฝั่ง');
  -- วันถัดไปก็ต้องเห็นด้วย (ผลตอบแทนของวันที่ 11 คิดจากราคาวันที่ 10 ที่ถูกแก้)
  perform pg_temp.want((select n_drift from public.facts_drift(5, 0.05) where trade_date = '2025-12-11') = 3,
    'วันถัดไปต้องเห็นส่วนต่างด้วย เพราะฐานของผลตอบแทนเปลี่ยน');
  -- เกณฑ์มาจากผู้เรียก: เกณฑ์ 5 จุด ต้องไม่นับ
  perform pg_temp.want((select n_drift from public.facts_drift(5, 5.0) where trade_date = '2025-12-10') = 0,
    'เกณฑ์ต้องมาจากพารามิเตอร์');
  perform pg_temp.ok('T17 ราคาถูกแก้หลังสร้างแผ่น → facts_drift เห็นและบอกกองที่แย่สุด');
end $$;

do $$
begin
  perform pg_temp.want(
    (select pronargdefaults from pg_proc where oid = 'public.facts_drift(integer,double precision)'::regprocedure) = 0,
    'facts_drift ต้องไม่มีค่าปริยาย — เกณฑ์อยู่ใน watchdog.py ที่เดียว');
  perform pg_temp.ok('T18 facts_drift ไม่มีเกณฑ์ซ่อนในฐานข้อมูล');
end $$;

select 'ALL SQL TESTS PASSED (n1_settle · T1-T18 + T4b)' as ผล;
