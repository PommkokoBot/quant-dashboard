\set ON_ERROR_STOP on
\pset tuples_only on
\pset format unaligned

-- ตัวช่วย: ล้างของเก่าก่อนแต่ละกลุ่ม
create or replace function pg_temp.reset_all() returns void language plpgsql as $$
begin
  -- ⚠️ ต้องลบตารางหลักก่อน แล้วค่อยลบคลัง
  -- ลบคลังก่อนแล้วลบตารางหลัก = trigger เก็บสำเนากลับเข้าคลังทันที
  -- (เจอตอนเขียนเทสต์ และเป็นหลักฐานว่า trigger ทำงานตอน delete จริง)
  delete from public.daily_brief;
  delete from public.daily_brief_revision;
end $$;

create or replace function pg_temp.ok(p_label text) returns void language plpgsql as $$
begin raise notice '[ok] %', p_label; end $$;

create or replace function pg_temp.want(p_cond boolean, p_msg text)
returns void language plpgsql as $$
begin
  -- ⚠️ ต้องเป็น `is not true` ไม่ใช่ `not p_cond`
  -- ถ้าตารางว่าง `select * into r` ไม่ error แต่ให้ r เป็น null ทุกคอลัมน์
  -- แล้วเงื่อนไขอย่าง r.archived_reason = 'delete' ให้ null
  -- ซึ่ง `not null` = null = ไม่เข้า if = เทสต์เงียบแทนที่จะแดง
  -- (mutant M10 รอดเพราะข้อนี้ · ดู mutate.py)
  if p_cond is not true then raise exception '❌ %', p_msg; end if;
end $$;


-- =====================================================================
-- T1 · update ที่เปลี่ยนเนื้อหา เก็บสำเนาของเดิมครบทุกคอลัมน์
-- =====================================================================
do $$
declare v_id bigint; r record;
begin
  perform pg_temp.reset_all();
  insert into public.daily_brief
    (trade_date, publish_date, body_th, body_json, model, prompt_version,
     status, validation_log)
  values ('2026-11-21', '2026-11-21', 'ฉบับที่หนึ่ง',
          '{"sections":[{"text":"เก่า"}]}'::jsonb, 'gemini-3.7-flash', 'v2.6',
          'held', '[{"code":"adjective_without_number"}]'::jsonb)
  returning id into v_id;

  update public.daily_brief
     set body_th = 'ฉบับที่สอง',
         body_json = '{"sections":[{"text":"ใหม่"}]}'::jsonb,
         status = 'published',
         validation_log = '[]'::jsonb
   where id = v_id;

  select * into r from public.daily_brief_revision;
  perform pg_temp.want(r.brief_id = v_id,              'brief_id ไม่ตรง');
  perform pg_temp.want(r.trade_date = '2026-11-21',    'trade_date ไม่ตรง');
  perform pg_temp.want(r.body_th = 'ฉบับที่หนึ่ง',        'เก็บเนื้อใหม่แทนเนื้อเก่า');
  perform pg_temp.want(r.body_json ->> 'sections' like '%เก่า%', 'body_json ไม่ใช่ของเดิม');
  perform pg_temp.want(r.status = 'held',              'เก็บสถานะใหม่แทนสถานะเดิม');
  perform pg_temp.want(jsonb_array_length(r.validation_log) = 1, 'validation_log เดิมหาย');
  perform pg_temp.want(r.model = 'gemini-3.7-flash',   'model ไม่ตรง');
  perform pg_temp.want(r.prompt_version = 'v2.6',      'prompt_version ไม่ตรง');
  perform pg_temp.want(r.publish_date = '2026-11-21',  'publish_date ไม่ตรง');
  perform pg_temp.want(r.archived_reason = 'update',   'archived_reason ไม่ใช่ update');
  perform pg_temp.want((select count(*) from public.daily_brief_revision) = 1,
                       'ควรมีสำเนาเดียว');
  -- และตารางหลักต้องเป็นค่าใหม่จริง trigger ต้องไม่ไปขวางการแก้
  perform pg_temp.want((select body_th from public.daily_brief where id = v_id)
                       = 'ฉบับที่สอง', 'ตารางหลักไม่ได้ถูกแก้');
  perform pg_temp.ok('T1 update เก็บสำเนาของเดิมครบทุกคอลัมน์ และตารางหลักยังถูกแก้ตามปกติ');
end $$;


-- =====================================================================
-- T2 · update ที่ไม่เปลี่ยนเนื้อหาอะไรเลย ต้องไม่สร้างสำเนา
--      (รอบที่โมเดลตอบเหมือนเดิมเป๊ะ ไม่ควรทำให้คลังบวม)
-- =====================================================================
do $$
declare v_id bigint;
begin
  perform pg_temp.reset_all();
  insert into public.daily_brief (trade_date, body_th, status)
  values ('2026-11-21', 'เหมือนเดิม', 'held') returning id into v_id;

  update public.daily_brief set body_th = 'เหมือนเดิม' where id = v_id;
  update public.daily_brief set status = 'held'        where id = v_id;

  perform pg_temp.want((select count(*) from public.daily_brief_revision) = 0,
                       'update ที่ไม่เปลี่ยนอะไรเลยไม่ควรเก็บสำเนา');
  perform pg_temp.ok('T2 update ที่เนื้อหาไม่เปลี่ยน ไม่สร้างสำเนา');
end $$;


-- =====================================================================
-- T3 · ยิงซ้ำสามครั้ง ได้สามสำเนา และแต่ละสำเนาคือ "ค่าก่อนการแก้ครั้งนั้น"
--      นี่คือรูปแบบจริงของหน้าต่างเสาร์-อาทิตย์-จันทร์
-- =====================================================================
do $$
declare v_id bigint; v_texts text[];
begin
  perform pg_temp.reset_all();
  insert into public.daily_brief (trade_date, body_th, status)
  values ('2026-11-21', 'เสาร์', 'held') returning id into v_id;

  update public.daily_brief set body_th = 'อาทิตย์' where id = v_id;
  update public.daily_brief set body_th = 'จันทร์'  where id = v_id;
  update public.daily_brief set body_th = 'อังคาร', status = 'published' where id = v_id;

  select array_agg(body_th order by archived_at, id)
    into v_texts from public.daily_brief_revision;

  perform pg_temp.want(array_length(v_texts, 1) = 3,
                       'ควรได้ 3 สำเนา ได้ ' || coalesce(array_length(v_texts,1),0)::text);
  perform pg_temp.want(v_texts = array['เสาร์','อาทิตย์','จันทร์'],
                       'ลำดับหรือเนื้อหาของสำเนาไม่ถูก: ' || v_texts::text);
  perform pg_temp.want((select body_th from public.daily_brief where id = v_id) = 'อังคาร',
                       'ฉบับปัจจุบันต้องเป็นฉบับล่าสุด');
  perform pg_temp.ok('T3 ยิงซ้ำ 3 ครั้งได้ 3 สำเนา เรียงถูก และฉบับปัจจุบันไม่ถูกแตะ');
end $$;


-- =====================================================================
-- T4 · delete ก็ต้องเก็บ · ของที่ถูกลบคือของที่เสียดายที่สุด
-- =====================================================================
do $$
declare v_id bigint; r record;
begin
  perform pg_temp.reset_all();
  insert into public.daily_brief (trade_date, body_th, status)
  values ('2026-11-21', 'ฉบับที่ถูกลบ', 'published') returning id into v_id;

  delete from public.daily_brief where id = v_id;

  select * into r from public.daily_brief_revision;
  perform pg_temp.want(r.archived_reason = 'delete', 'archived_reason ไม่ใช่ delete');
  perform pg_temp.want(r.body_th = 'ฉบับที่ถูกลบ',      'เนื้อหาไม่ถูกเก็บ');
  perform pg_temp.want(r.status = 'published',        'สถานะไม่ถูกเก็บ');
  perform pg_temp.want((select count(*) from public.daily_brief) = 0,
                       'แถวต้องหายจากตารางหลักจริง');
  perform pg_temp.ok('T4 delete เก็บสำเนาพร้อมเหตุผล และแถวหายจากตารางหลักจริง');
end $$;


-- =====================================================================
-- T5 · insert ไม่สร้างสำเนา · ฉบับแรกของวันไม่ใช่ "ประวัติ"
-- =====================================================================
do $$
begin
  perform pg_temp.reset_all();
  insert into public.daily_brief (trade_date, body_th) values ('2026-11-21', 'แรก');
  insert into public.daily_brief (trade_date, body_th) values ('2026-11-22', 'แรกอีกวัน');
  perform pg_temp.want((select count(*) from public.daily_brief_revision) = 0,
                       'insert ไม่ควรสร้างสำเนา');
  perform pg_temp.ok('T5 insert ไม่สร้างสำเนา');
end $$;


-- =====================================================================
-- T6 · null-safe · คอลัมน์ส่วนใหญ่เป็น null ได้
--      ถ้าใช้ <> แทน `is distinct from` การแก้จาก null เป็นค่า
--      (และกลับกัน) จะหลุดไปเงียบ ๆ โดยไม่มีสำเนา
-- =====================================================================
do $$
declare v_id bigint;
begin
  perform pg_temp.reset_all();
  insert into public.daily_brief (trade_date, body_th, model)
  values ('2026-11-21', 'มีเนื้อ', null) returning id into v_id;

  update public.daily_brief set model = 'gemini-3.7-flash' where id = v_id;  -- null → ค่า
  perform pg_temp.want((select count(*) from public.daily_brief_revision) = 1,
                       'แก้จาก null เป็นค่า ต้องเก็บสำเนา');

  update public.daily_brief set model = null where id = v_id;               -- ค่า → null
  perform pg_temp.want((select count(*) from public.daily_brief_revision) = 2,
                       'แก้จากค่าเป็น null ต้องเก็บสำเนา');

  update public.daily_brief set body_json = null where id = v_id;           -- null → null
  perform pg_temp.want((select count(*) from public.daily_brief_revision) = 2,
                       'null → null ไม่ควรเก็บสำเนา');
  perform pg_temp.ok('T6 null-safe: null↔ค่า เก็บ · null→null ไม่เก็บ');
end $$;


-- =====================================================================
-- T7 · created_at ที่เก็บต้องเป็นของต้นฉบับ ไม่ใช่เวลาที่เก็บ
--      ไม่งั้นจะตอบไม่ได้ว่าฉบับนั้นถูกเขียนขึ้นเมื่อไร
-- =====================================================================
do $$
declare v_id bigint; v_created timestamptz; r record;
begin
  perform pg_temp.reset_all();
  insert into public.daily_brief (trade_date, body_th, created_at)
  values ('2026-11-21', 'เก่ามาก', '2020-01-02 03:04:05+00') returning id into v_id;

  update public.daily_brief set body_th = 'ใหม่' where id = v_id;

  select * into r from public.daily_brief_revision;
  perform pg_temp.want(r.created_at = '2020-01-02 03:04:05+00',
                       'created_at ไม่ใช่ของต้นฉบับ: ' || r.created_at::text);
  perform pg_temp.want(r.archived_at > '2024-01-01',
                       'archived_at ควรเป็นเวลาปัจจุบัน');
  perform pg_temp.ok('T7 created_at เป็นของต้นฉบับ · archived_at เป็นเวลาที่เก็บ');
end $$;


-- =====================================================================
-- T8 · ของเดิมไม่ถูกกระทบ: unique index "หนึ่ง published ต่อวัน" ยังทำงาน
-- =====================================================================
do $$
declare v_err text;
begin
  perform pg_temp.reset_all();
  insert into public.daily_brief (trade_date, body_th, status)
  values ('2026-11-21', 'ฉบับแรก', 'published');
  begin
    insert into public.daily_brief (trade_date, body_th, status)
    values ('2026-11-21', 'ฉบับซ้อน', 'published');
    perform pg_temp.want(false, 'ควรถูกปฏิเสธด้วย unique index');
  exception when unique_violation then
    null;  -- ถูกต้อง
  end;
  perform pg_temp.ok('T8 unique index หนึ่ง published ต่อวัน ยังทำงานเหมือนเดิม');
end $$;


-- =====================================================================
-- T9 · RLS · อ่านได้เฉพาะ authenticated · ไม่มีใครเขียนได้
-- =====================================================================
do $$
declare v_id bigint; v_n int;
begin
  perform pg_temp.reset_all();
  insert into public.daily_brief (trade_date, body_th) values ('2026-11-21','ก')
  returning id into v_id;
  update public.daily_brief set body_th = 'ข' where id = v_id;
end $$;

begin;
set local role authenticated;
do $$
declare v_n int;
begin
  select count(*) into v_n from public.daily_brief_revision;
  perform pg_temp.want(v_n = 1, 'authenticated ต้องอ่านคลังได้ · เห็น ' || v_n::text || ' แถว');

  begin
    insert into public.daily_brief_revision
      (brief_id, trade_date, status, created_at, archived_reason)
    values (1, '2026-11-21', 'held', now(), 'update');
    perform pg_temp.want(false, 'authenticated ไม่ควรเขียนคลังได้');
  exception when insufficient_privilege then null;
  end;

  -- ไม่มี policy ให้ลบ · คำสั่งจะไม่ error แต่ต้องลบไม่ได้สักแถว
  delete from public.daily_brief_revision;
  select count(*) into v_n from public.daily_brief_revision;
  perform pg_temp.want(v_n = 1, 'authenticated ลบคลังได้ ซึ่งต้องทำไม่ได้');
end $$;
reset role;
commit;

begin;
set local role anon;
do $$
declare v_n int;
begin
  select count(*) into v_n from public.daily_brief_revision;
  perform pg_temp.want(v_n = 0, 'anon ต้องไม่เห็นคลังเลย · เห็น ' || v_n::text || ' แถว');
end $$;
reset role;
commit;

do $$ begin perform pg_temp.ok('T9 RLS: authenticated อ่านได้อย่างเดียว · anon ไม่เห็น · เขียน/ลบไม่ได้'); end $$;


-- =====================================================================
-- T10 · trigger ไม่ยุ่งกับแถวอื่น · แก้วันหนึ่งไม่กระทบอีกวัน
-- =====================================================================
do $$
declare v_a bigint; v_b bigint;
begin
  perform pg_temp.reset_all();
  insert into public.daily_brief (trade_date, body_th) values ('2026-11-21','A') returning id into v_a;
  insert into public.daily_brief (trade_date, body_th) values ('2026-11-22','B') returning id into v_b;
  update public.daily_brief set body_th = 'A2' where id = v_a;

  perform pg_temp.want((select count(*) from public.daily_brief_revision) = 1,
                       'ควรมีสำเนาเดียว');
  perform pg_temp.want((select trade_date from public.daily_brief_revision) = '2026-11-21',
                       'สำเนาต้องเป็นของวันที่ถูกแก้เท่านั้น');
  perform pg_temp.want((select body_th from public.daily_brief where id = v_b) = 'B',
                       'แถวอื่นต้องไม่ถูกแตะ');
  perform pg_temp.ok('T10 แก้แถวหนึ่งไม่กระทบแถวอื่น');
end $$;

select 'ALL SQL TESTS PASSED' as ผล;
