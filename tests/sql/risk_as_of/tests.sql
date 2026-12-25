\set ON_ERROR_STOP on
\pset tuples_only on
\pset format unaligned

-- =====================================================================
-- ชุด risk_as_of · ทดสอบ sql/2026-12-25_risk_as_of.sql
-- ตัวเทียบ: legacy.risk_metrics (สูตรก่อนแก้) บนฐานที่ลบบาร์หลังวัน D ทิ้งจริง
-- = คำตอบที่ระบบเดิมจะให้ถ้าวันนี้คือวัน D
-- =====================================================================

create function pg_temp.ok(p text) returns void language plpgsql as $$ begin raise notice '[ok] %', p; end $$;
create function pg_temp.want(c boolean, m text) returns void language plpgsql as $$
begin if c is not true then raise exception '❌ %', m; end if; end $$;
-- บาร์ที่ n นับจากล่าสุด (0 = ล่าสุด)
create function pg_temp.bar(n int) returns date language sql as $$
  select date from (select distinct date from public.ohlcv_daily) d order by date desc offset n limit 1 $$;

do $$
declare v int;
begin
  select count(*) into v from ((select * from public.risk_metrics(null) except select * from legacy.risk_metrics(null))
    union all (select * from legacy.risk_metrics(null) except select * from public.risk_metrics(null))) z;
  perform pg_temp.want(v = 0, 'risk_metrics(null) ต้องเท่าสูตรเดิมทุกช่อง');
  perform pg_temp.want((select count(*) from public.risk_metrics()) = 5, 'เรียกแบบไม่ส่งพารามิเตอร์ต้องได้ 5 กองที่เปิดใช้');
  perform pg_temp.want((select array_agg(instrument_id) from public.risk_metrics(array[2]::bigint[])) = array[2]::bigint[],
    'ส่งรายชื่อ (แบบหน้าเว็บ) ต้องได้เฉพาะกองนั้น');
  perform pg_temp.ok('R1 risk_metrics เดิม: ผลและวิธีเรียกไม่เปลี่ยน');
end $$;

do $$
declare v_d date; v_k int; v int;
begin
  foreach v_k in array array[1, 9, 30] loop
    v_d := pg_temp.bar(v_k);
    create temp table got as select * from public.risk_metrics_as_of(null, v_d);
    begin
      delete from public.ohlcv_daily where date > v_d;
      create temp table want_t as select * from legacy.risk_metrics(null);
      select count(*) into v from ((select * from got except select * from want_t) union all (select * from want_t except select * from got)) z;
      raise exception using errcode = 'QD001', message = v::text;   -- ย้อนการลบ
    exception when sqlstate 'QD001' then v := sqlerrm::int;
    end;
    perform pg_temp.want(v = 0, format('ย้อน %s บาร์ (%s) ต่างจากตัวเทียบ %s แถว', v_k, v_d, v));
    perform pg_temp.want((select max(as_of) from got) = v_d, 'as_of ต้องเป็นวันที่ขอ');
    drop table got;
  end loop;
  perform pg_temp.ok('R2 ค่าย้อนหลัง = สูตรเดิมบนฐานที่ไม่มีข้อมูลหลังวันนั้น');
end $$;

do $$
declare v_d date := pg_temp.bar(400); r record;
begin
  select * into r from public.risk_metrics_as_of(array[1]::bigint[], v_d);
  perform pg_temp.want(r.bars = 252 and r.as_of = v_d and r.atr_pctile_1y is not null,
    format('ย้อน 400 บาร์ต้องได้หน้าต่างเต็ม 252 (ได้ %s)', r.bars));
  perform pg_temp.ok('R3 หน้าต่างนับจากวันที่ขอ ไม่ใช่วันนี้');
end $$;

do $$
declare r record; n record;
begin
  select * into n from public.risk_metrics_as_of(null, pg_temp.bar(0)) where instrument_id = (select id from public.instruments where ticker='NEW');
  perform pg_temp.want(n.atr_pct is null and n.pos_52w is not null, 'กองที่มีไม่ถึง 14 บาร์: ATR ต้องเป็น null ไม่ใช่เลขมั่ว');
  perform pg_temp.want(not exists (select 1 from public.risk_metrics_as_of(null, pg_temp.bar(5)) x join public.instruments i on i.id=x.instrument_id where not i.is_active),
    'กองที่ปิดใช้ต้องไม่ออก');
  perform pg_temp.ok('R4 กองใหม่และกองที่ปิดใช้');
end $$;

do $$
declare v_d date := pg_temp.bar(5); b record; f jsonb; l jsonb; v int;
begin
  -- ยืนยันบั๊ก: ของเดิมเว้น risk ในแผ่นย้อนหลัง
  select * into b from legacy.build_daily_facts(v_d, true);
  perform pg_temp.want(b.created, 'ของเดิมต้องสร้างแผ่นได้: ' || b.reason);
  select facts into l from public.daily_facts where trade_date = v_d;
  perform pg_temp.want(l->'groups'->'risk'->>'available' = 'false', 'ของเดิมต้องไม่มี risk (ไม่งั้นเทสต์นี้ไม่ได้วัดบั๊ก)');

  select * into b from public.build_daily_facts(v_d, true);
  perform pg_temp.want(b.created and b.n_groups = 13, 'ต้องสร้างได้ครบ 13 กลุ่ม: ' || b.reason);
  select facts into f from public.daily_facts where trade_date = v_d;
  perform pg_temp.want(f->'meta'->>'source' = 'backfilled' and f->'groups'->'risk'->>'available' = 'true', 'แผ่นย้อนหลังต้องมี risk');
  select count(*) into v from public.risk_metrics_as_of(null, v_d) r join public.instruments i on i.id = r.instrument_id
   where f->'groups'->'risk'->'values'->i.ticker = jsonb_build_array(r.atr_pct, r.atr_pctile_1y, r.pos_52w, r.pct_from_high);
  perform pg_temp.want(v = 5, format('ค่าในแผ่นต้องเป็นของวันข้อมูล ครบ 5 กอง (ได้ %s)', v));
  perform pg_temp.want(f->'groups'->'health'->>'available' = 'false', 'health ของแผ่นย้อนหลังต้องยังเว้นไว้');
  perform pg_temp.want((f->'groups') - 'risk' = (l->'groups') - 'risk', 'อีก 12 กลุ่มต้องไม่เปลี่ยน');
  perform pg_temp.want(f->'meta'->'lineage' ? 'risk_metrics_as_of', 'ลายเซ็นสูตรต้องมีตัวใหม่');
  perform pg_temp.ok('R5 แผ่นย้อนหลังมี risk ณ วันนั้น · กลุ่มอื่นเหมือนเดิม');
end $$;

do $$
declare v_d date := pg_temp.bar(0); f jsonb; l jsonb;
begin
  perform legacy.build_daily_facts(v_d, true);
  select facts into l from public.daily_facts where trade_date = v_d;
  perform public.build_daily_facts(v_d, true);
  select facts into f from public.daily_facts where trade_date = v_d;
  perform pg_temp.want(f->'meta'->>'source' = 'live', 'ต้องเป็นแผ่น live');
  perform pg_temp.want(f->'groups'->'risk'->'values' = l->'groups'->'risk'->'values', 'แผ่นวันล่าสุดต้องได้ค่าเท่าเดิม');
  perform pg_temp.want(f->'groups'->'health'->>'available' = 'true', 'health ของแผ่น live ต้องอยู่');
  perform pg_temp.ok('R6 แผ่นวันล่าสุดไม่เปลี่ยน');
end $$;

do $$
begin
  perform pg_temp.want((select count(*) from pg_proc where proname='risk_metrics' and pronamespace='public'::regnamespace) = 1,
    'risk_metrics ต้องมีตัวเดียว ไม่งั้น PostgREST เลือกไม่ถูก');
  perform pg_temp.want((select pronargdefaults from pg_proc where proname='risk_metrics_as_of') = 0, 'risk_metrics_as_of ต้องบังคับระบุวันที่');
  perform pg_temp.want((select bool_and('search_path=public, pg_temp' = any(proconfig)) from pg_proc
     where pronamespace='public'::regnamespace and proname in ('risk_metrics','risk_metrics_as_of','build_daily_facts')), 'search_path ครบสามตัว');
  perform pg_temp.want((select 'statement_timeout=60s' = any(proconfig) from pg_proc where oid='public.build_daily_facts(date,boolean)'::regprocedure), 'timeout ของ build_daily_facts');
  perform pg_temp.want(has_function_privilege('authenticated','public.risk_metrics(bigint[])','execute'), 'หน้าเว็บยังต้องเรียกได้');
  perform pg_temp.ok('R7 ลายเซ็น · proconfig · สิทธิ์');
end $$;

select 'ALL SQL TESTS PASSED (risk_as_of · R1-R7)' as ผล;
