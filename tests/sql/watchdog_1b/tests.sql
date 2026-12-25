\set ON_ERROR_STOP on
\pset tuples_only on
\pset format unaligned

-- =====================================================================
-- ชุด watchdog_1b · ทดสอบ sql/2026-12-25_watchdog_1b.sql
-- T1-T8  ด่านความถูกต้อง (N2 + bars_ahead_of_spy)
-- T9-T11 function_settings() และสิทธิ์
-- =====================================================================

create or replace function pg_temp.ok(p_label text) returns void language plpgsql as $$
begin raise notice '[ok] %', p_label; end $$;

-- `is not true` ไม่ใช่ `not p_cond` — เงื่อนไขที่ได้ null ต้องแดง ไม่ใช่เงียบ
create or replace function pg_temp.want(p_cond boolean, p_msg text)
returns void language plpgsql as $$
begin
  if p_cond is not true then raise exception '❌ %', p_msg; end if;
end $$;

create or replace function pg_temp.reset_all() returns void language plpgsql as $$
begin
  delete from public.ohlcv_daily;
  delete from public.instruments;
end $$;

create or replace function pg_temp.inst(p_ticker text, p_active boolean default true)
returns void language sql as $$
  insert into public.instruments (ticker, name, category, market, is_active)
  values (p_ticker, p_ticker, 'test', 'US', p_active);
$$;

-- บาร์ปกติ: ราคา 100 · adj = close · volume 1000
create or replace function pg_temp.bar(p_ticker text, p_date date) returns void language sql as $$
  insert into public.ohlcv_daily (instrument_id, date, open, high, low, close, adj_close, volume)
  select id, p_date, 100, 101, 99, 100, 100, 1000 from public.instruments where ticker = p_ticker;
$$;

-- ใส่บาร์ทุกวันในชุด ยกเว้นวันที่บอกให้ข้าม
create or replace function pg_temp.bars(p_ticker text, p_days date[], p_skip date[] default '{}')
returns void language sql as $$
  select pg_temp.bar(p_ticker, d) from unnest(p_days) d where not (d = any(p_skip));
$$;

-- ปฏิทินทดสอบ: 10 วันทำการ 1-12 ธ.ค. 2025 (ไม่มีเสาร์อาทิตย์ · ไม่ได้ใกล้วันนี้ จึงไม่ชนด่าน 90 วัน)
create or replace function pg_temp.days() returns date[] language sql as $$
  select array_agg(d::date order by d)
  from generate_series('2025-12-01'::date, '2025-12-12'::date, '1 day') d
  where extract(isodow from d) < 6;
$$;

create or replace function pg_temp.chk(p_name text)
returns table(status text, bad_rows bigint) language sql as $$
  select r.status, r.bad_rows from public.data_integrity_report() r where r.check_name = p_name;
$$;

create or replace function pg_temp.old_chk(p_name text)
returns table(status text, bad_rows bigint) language sql as $$
  select r.status, r.bad_rows from legacy.data_integrity_report_v1() r where r.check_name = p_name;
$$;

-- ข้อมูลพื้นฐาน: SPY · AAA · BBB ครบทุกวัน
create or replace function pg_temp.seed_clean() returns void language plpgsql as $$
begin
  perform pg_temp.reset_all();
  perform pg_temp.inst('SPY'); perform pg_temp.inst('AAA'); perform pg_temp.inst('BBB');
  perform pg_temp.bars('SPY', pg_temp.days());
  perform pg_temp.bars('AAA', pg_temp.days());
  perform pg_temp.bars('BBB', pg_temp.days());
end $$;


-- =====================================================================
-- T1 · ข้อมูลสะอาด: ได้ 6 ด่าน ชื่อตรงตามนี้ ทุกตัว ok และ bad_rows = 0
-- =====================================================================
do $$
declare v_names text[];
begin
  perform pg_temp.seed_clean();
  select array_agg(check_name order by check_name) into v_names from public.data_integrity_report();
  perform pg_temp.want(v_names = array['adjustment_consistency','bars_ahead_of_spy','impossible_bars',
                                       'missing_trading_days','nulls','zero_volume_recent'],
                       'ชื่อด่านต้องเป็นหกตัวนี้ · ได้ ' || coalesce(v_names::text, 'null'));
  perform pg_temp.want((select count(*) from public.data_integrity_report()
                        where status <> 'ok' or bad_rows <> 0) = 0,
                       'ข้อมูลสะอาดต้อง ok ทุกด่าน');
  perform pg_temp.ok('T1 ข้อมูลสะอาด · หกด่าน ok ทั้งหมด');
end $$;


-- =====================================================================
-- T2 · AAA ขาดหนึ่งวันกลางช่วง → missing warn 1 · bars_ahead ok
-- =====================================================================
do $$
declare d date[] := pg_temp.days(); r record;
begin
  perform pg_temp.seed_clean();
  delete from public.ohlcv_daily where date = d[5]
    and instrument_id = (select id from public.instruments where ticker='AAA');
  select * into r from pg_temp.chk('missing_trading_days');
  perform pg_temp.want(r.status = 'warn' and r.bad_rows = 1,
                       'รูหนึ่งวันต้องได้ warn 1 · ได้ ' || r.status || ' ' || r.bad_rows);
  select * into r from pg_temp.chk('bars_ahead_of_spy');
  perform pg_temp.want(r.status = 'ok' and r.bad_rows = 0, 'ไม่มีบาร์เกิน ต้อง ok');
  perform pg_temp.ok('T2 รูหนึ่งวันถูกนับ');
end $$;


-- =====================================================================
-- T3 · N2 ข้ามกอง: AAA ขาดหนึ่งวัน · BBB มีบาร์ในวันที่ SPY ไม่มี
--      นิยามเดิมต้องได้ ok ปลอม (พิสูจน์ว่าข้อมูลนี้จับ N2 ได้จริง)
--      นิยามใหม่ต้องได้ missing warn 1 และ bars_ahead warn 1
-- =====================================================================
do $$
declare d date[] := pg_temp.days(); r record;
begin
  perform pg_temp.seed_clean();
  delete from public.ohlcv_daily where date = d[5]
    and instrument_id = (select id from public.instruments where ticker='AAA');
  -- วันเสาร์กลางช่วง ซึ่ง SPY ไม่มี
  perform pg_temp.bar('BBB', '2025-12-06');

  select * into r from pg_temp.old_chk('missing_trading_days');
  perform pg_temp.want(r.status = 'ok' and r.bad_rows = 0,
                       'ข้อมูลทดสอบต้องทำให้นิยามเดิมขึ้น ok ปลอม · ได้ ' || r.status || ' ' || r.bad_rows);

  select * into r from pg_temp.chk('missing_trading_days');
  perform pg_temp.want(r.status = 'warn' and r.bad_rows = 1,
                       'นิยามใหม่ต้องเห็นรู · ได้ ' || r.status || ' ' || r.bad_rows);
  select * into r from pg_temp.chk('bars_ahead_of_spy');
  perform pg_temp.want(r.status = 'warn' and r.bad_rows = 1,
                       'นิยามใหม่ต้องเห็นบาร์เกิน · ได้ ' || r.status || ' ' || r.bad_rows);
  perform pg_temp.ok('T3 N2 ข้ามกอง · เดิม ok ปลอม · ใหม่เห็นทั้งสองปัญหา');
end $$;


-- =====================================================================
-- T4 · N2 ในกองเดียว: AAA ขาดหนึ่งวัน และมีบาร์เกินหนึ่งวัน
-- =====================================================================
do $$
declare d date[] := pg_temp.days(); r record;
begin
  perform pg_temp.seed_clean();
  delete from public.ohlcv_daily where date = d[3]
    and instrument_id = (select id from public.instruments where ticker='AAA');
  perform pg_temp.bar('AAA', '2025-12-07');   -- อาทิตย์

  select * into r from pg_temp.old_chk('missing_trading_days');
  perform pg_temp.want(r.status = 'ok', 'นิยามเดิมต้องหักล้างในกองเดียวจนได้ ok · ได้ ' || r.status);
  select * into r from pg_temp.chk('missing_trading_days');
  perform pg_temp.want(r.status = 'warn' and r.bad_rows = 1, 'ใหม่ต้องได้ warn 1 · ได้ ' || r.bad_rows);
  select * into r from pg_temp.chk('bars_ahead_of_spy');
  perform pg_temp.want(r.status = 'warn' and r.bad_rows = 1, 'ใหม่ต้องเห็นบาร์เกิน 1');
  perform pg_temp.ok('T4 N2 ในกองเดียว');
end $$;


-- =====================================================================
-- T5 · SPY เองขาดหนึ่งวันที่กองอื่นมี → bars_ahead นับทุกกองที่มีวันนั้น
-- =====================================================================
do $$
declare d date[] := pg_temp.days(); r record;
begin
  perform pg_temp.seed_clean();
  delete from public.ohlcv_daily where date = d[4]
    and instrument_id = (select id from public.instruments where ticker='SPY');
  select * into r from pg_temp.chk('bars_ahead_of_spy');
  perform pg_temp.want(r.status = 'warn' and r.bad_rows = 2,
                       'AAA และ BBB มีวันที่ SPY ขาด ต้องได้ 2 · ได้ ' || r.bad_rows);
  select * into r from pg_temp.chk('missing_trading_days');
  perform pg_temp.want(r.status = 'ok' and r.bad_rows = 0,
                       'ไม่มีกองไหนขาดวันของ SPY ต้อง ok · ได้ ' || r.bad_rows);
  perform pg_temp.ok('T5 SPY ขาดเอง → bars_ahead เห็น');
end $$;


-- =====================================================================
-- T6 · กองที่ปิดใช้ไม่ถูกนับทั้งสองด่าน
-- =====================================================================
do $$
declare d date[] := pg_temp.days(); r record;
begin
  perform pg_temp.seed_clean();
  perform pg_temp.inst('OFF', false);
  perform pg_temp.bars('OFF', d, array[d[2], d[6]]);
  perform pg_temp.bar('OFF', '2025-12-06');
  select * into r from pg_temp.chk('missing_trading_days');
  perform pg_temp.want(r.status = 'ok', 'กองที่ปิดใช้ต้องไม่ถูกนับรู · ได้ ' || r.bad_rows);
  select * into r from pg_temp.chk('bars_ahead_of_spy');
  perform pg_temp.want(r.status = 'ok', 'กองที่ปิดใช้ต้องไม่ถูกนับบาร์เกิน · ได้ ' || r.bad_rows);
  perform pg_temp.ok('T6 กองที่ปิดใช้ไม่ถูกนับ');
end $$;


-- =====================================================================
-- T7 · กองที่เริ่มทีหลัง: วันก่อนบาร์แรกของกองไม่นับเป็นรู
--      (ช่วงของแต่ละกองคือบาร์แรกถึงบาร์สุดท้ายของกองนั้น ไม่ใช่ของ SPY)
-- =====================================================================
do $$
declare d date[] := pg_temp.days(); r record;
begin
  perform pg_temp.seed_clean();
  perform pg_temp.inst('NEW');
  perform pg_temp.bars('NEW', d[6:10]);
  select * into r from pg_temp.chk('missing_trading_days');
  perform pg_temp.want(r.status = 'ok' and r.bad_rows = 0,
                       'กองที่เริ่มทีหลังต้องไม่มีรู · ได้ ' || r.bad_rows);
  -- แต่ถ้าขาดในช่วงของตัวเอง ต้องนับ
  delete from public.ohlcv_daily where date = d[8]
    and instrument_id = (select id from public.instruments where ticker='NEW');
  select * into r from pg_temp.chk('missing_trading_days');
  perform pg_temp.want(r.bad_rows = 1, 'รูในช่วงของตัวเองต้องนับ · ได้ ' || r.bad_rows);
  perform pg_temp.ok('T7 ช่วงของกองคือบาร์แรกถึงบาร์สุดท้ายของมันเอง');
end $$;


-- =====================================================================
-- T8 · ด่านที่ไม่ได้ตั้งใจเปลี่ยน ให้ผลเท่านิยามเดิมทุกแถว บนข้อมูลที่มีปัญหาทุกแบบ
--      และ data_integrity_report ยังมี search_path ติดอยู่ + สิทธิ์เดิมไม่หาย
-- =====================================================================
do $$
declare d date[] := pg_temp.days(); v_diff int;
begin
  perform pg_temp.seed_clean();
  update public.ohlcv_daily set volume = null where date = d[1]
    and instrument_id = (select id from public.instruments where ticker='AAA');
  update public.ohlcv_daily set high = 90 where date = d[2]
    and instrument_id = (select id from public.instruments where ticker='BBB');
  update public.ohlcv_daily set adj_close = 50 where date = d[9]
    and instrument_id = (select id from public.instruments where ticker='AAA');
  perform pg_temp.inst('ZVOL');
  insert into public.ohlcv_daily (instrument_id, date, open, high, low, close, adj_close, volume)
  select id, current_date - 3, 1, 1, 1, 1, 1, 0 from public.instruments where ticker='ZVOL';

  select count(*) into v_diff from (
    (select check_name, status, bad_rows, detail from public.data_integrity_report()
      where check_name in ('nulls','impossible_bars','adjustment_consistency','zero_volume_recent')
     except
     select check_name, status, bad_rows, detail from legacy.data_integrity_report_v1()
      where check_name in ('nulls','impossible_bars','adjustment_consistency','zero_volume_recent'))
    union all
    (select check_name, status, bad_rows, detail from legacy.data_integrity_report_v1()
      where check_name in ('nulls','impossible_bars','adjustment_consistency','zero_volume_recent')
     except
     select check_name, status, bad_rows, detail from public.data_integrity_report()
      where check_name in ('nulls','impossible_bars','adjustment_consistency','zero_volume_recent'))
  ) x;
  perform pg_temp.want(v_diff = 0, 'สี่ด่านเดิมต้องให้ผลเท่านิยามเดิม · ต่างกัน ' || v_diff || ' แถว');
  perform pg_temp.want((select count(*) from public.data_integrity_report()
                        where check_name in ('nulls','impossible_bars','adjustment_consistency','zero_volume_recent')
                          and status <> 'ok') = 4,
                       'ข้อมูลชุดนี้ต้องทำให้สี่ด่านเดิมดังครบ (ไม่งั้นการเทียบไม่ได้พิสูจน์อะไร)');

  perform pg_temp.want((select proconfig from pg_proc
                        where oid = 'public.data_integrity_report()'::regprocedure)
                       = array['search_path=public, pg_temp'],
                       'data_integrity_report ต้องยังมี search_path ติดอยู่');
  perform pg_temp.want(has_function_privilege('service_role', 'public.data_integrity_report()', 'execute')
                   and has_function_privilege('authenticated', 'public.data_integrity_report()', 'execute'),
                       'สิทธิ์เดิมของ data_integrity_report ต้องไม่หาย');
  perform pg_temp.ok('T8 สี่ด่านเดิมไม่เปลี่ยน · search_path และสิทธิ์ยังอยู่');
end $$;


-- =====================================================================
-- T9 · function_settings() คืนลายเซ็นในรูปที่ watchdog ใช้เทียบ และค่าครบ
-- =====================================================================
do $$
declare v text[];
begin
  select settings into v from public.function_settings() where fn = 'build_daily_facts(date,boolean)';
  perform pg_temp.want(v @> array['search_path=public, pg_temp','statement_timeout=60s'],
                       'build_daily_facts(date,boolean) ต้องมีทั้งสองค่า · ได้ ' || coalesce(v::text,'(ไม่เจอแถว)'));
  select settings into v from public.function_settings() where fn = 'catch_up_daily_facts(integer)';
  perform pg_temp.want(v @> array['search_path=public, pg_temp','statement_timeout=60s'],
                       'catch_up_daily_facts(integer) ต้องมีทั้งสองค่า · ได้ ' || coalesce(v::text,'(ไม่เจอแถว)'));
  select settings into v from public.function_settings() where fn = 'no_settings_fn()';
  perform pg_temp.want(v = '{}'::text[], 'ฟังก์ชันที่ไม่มีค่าติดต้องได้ array ว่าง ไม่ใช่ null · ได้ ' || coalesce(v::text,'null'));
  perform pg_temp.want(not exists (select 1 from public.function_settings() where fn like '%outside_fn%'),
                       'ฟังก์ชันนอก public ต้องไม่โผล่');
  perform pg_temp.want((select count(*) from public.function_settings() where fn like 'legacy.%') = 0,
                       'ต้องไม่มีฟังก์ชันของ schema อื่น');
  perform pg_temp.ok('T9 function_settings คืนลายเซ็นและค่าถูกต้อง');
end $$;


-- =====================================================================
-- T10 · ฟังก์ชันรายงานความจริงหลัง create or replace ที่ลืม set (เหตุที่ด่านนี้ต้องมี)
--      ทำใน transaction แล้ว rollback เพื่อไม่ให้กระทบกลุ่มอื่น
-- =====================================================================
begin;
create or replace function public.build_daily_facts(p_date date, p_force boolean default false)
 returns integer language plpgsql as $$ begin return 1; end $$;
do $$
declare v text[];
begin
  select settings into v from public.function_settings() where fn = 'build_daily_facts(date,boolean)';
  perform pg_temp.want(not ('statement_timeout=60s' = any(v)),
                       'หลัง replace ที่ไม่มี set ต้องเห็นว่าค่าหาย · ได้ ' || coalesce(v::text,'null'));
  perform pg_temp.ok('T10 create or replace ล้างค่า → function_settings รายงานว่าหาย');
end $$;
rollback;


-- =====================================================================
-- T11 · สิทธิ์: service_role เรียกได้ · anon / authenticated / PUBLIC เรียกไม่ได้
-- =====================================================================
do $$
begin
  perform pg_temp.want(has_function_privilege('service_role', 'public.function_settings()', 'execute'),
                       'service_role ต้องเรียกได้');
  perform pg_temp.want(not has_function_privilege('anon', 'public.function_settings()', 'execute'),
                       'anon ต้องเรียกไม่ได้');
  perform pg_temp.want(not has_function_privilege('authenticated', 'public.function_settings()', 'execute'),
                       'authenticated ต้องเรียกไม่ได้');
  perform pg_temp.want(not exists (
      select 1 from pg_proc p, aclexplode(p.proacl) a
      where p.oid = 'public.function_settings()'::regprocedure and a.grantee = 0),
    'PUBLIC ต้องไม่มีสิทธิ์');
  perform pg_temp.ok('T11 สิทธิ์ของ function_settings ถูกจำกัดเฉพาะ service_role');
end $$;

-- ลองเรียกจริงในฐานะ anon ต้องโดนปฏิเสธ
do $$
declare v_denied boolean := false;
begin
  set local role anon;
  begin
    perform * from public.function_settings();
  exception when insufficient_privilege then v_denied := true;
  end;
  reset role;
  perform pg_temp.want(v_denied, 'anon เรียกจริงต้องได้ permission denied');
  perform pg_temp.ok('T11b anon เรียกจริงแล้วถูกปฏิเสธ');
end $$;

select 'ALL SQL TESTS PASSED (watchdog_1b · T1-T11)' as ผล;
