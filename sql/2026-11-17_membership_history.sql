-- =====================================================================
-- 2026-11-17_membership_history.sql
-- ประวัติทะเบียนรายวัน — ถ่ายรูปทะเบียนกองและสมาชิก universe ทุกวัน
-- แล้วเทียบรูปต่อรูปด้วย view เพื่อกัน survivorship bias ของ backtest
--
-- ⚠️ ไฟล์นี้เป็น "บันทึก" ไม่ใช่การเปลี่ยนแปลงใหม่
--    ของจริงถูกรันบนฐานข้อมูลไปแล้วเมื่อ 17 พ.ย. 2026 แต่ไฟล์ตกหล่น
--    ไม่ได้เข้า repo ตามกติกา §7.4 · ไฟล์นี้ประกอบขึ้นใหม่เมื่อ 2 ธ.ค. 2026
--    **จากนิยามจริงในฐานข้อมูล** (pg_get_viewdef / pg_get_functiondef /
--    information_schema / pg_indexes / pg_policies / cron.job)
--    ไม่ได้เขียนจากความจำและไม่ได้เขียนจากเอกสาร
--
--    ดังนั้น: รันไฟล์นี้บนฐานข้อมูลจริงอีกครั้งต้องไม่เปลี่ยนอะไรเลย
--    (ทุกคำสั่งเป็น if not exists / create or replace / upsert ของ pg_cron)
--
-- สิ่งที่รอบนั้นสร้างไว้ มี 9 ชิ้น:
--   ตาราง 3 : instrument_snapshot · universe_def_snapshot · universe_member_snapshot
--   view  4 : instrument_changes · universe_def_changes · universe_member_changes
--             + membership_changes (รวมสามตัวบนเป็นมุมเดียว)
--   ฟังก์ชัน 1 : snapshot_membership(p_date date)
--   cron  1 : daily-membership-snapshot เวลา 20 1 * * * (UTC)
--
-- ข้อควรรู้สองข้อที่ตัวไฟล์เองบอกไม่ได้:
--   1) นิยามของ view ด้านล่างเป็น "รูปที่ Postgres normalize แล้ว" ที่ดึงออกมา
--      จากฐานข้อมูลจริง (PostgreSQL 17.6) ไม่ใช่รูปที่มนุษย์เขียน — ตั้งใจให้
--      เป็นแบบนี้เพื่อให้เทียบไบต์กับของจริงได้ · ถ้าจะแก้ view ในอนาคต
--      ให้แก้แล้วดึงรูป normalize ใหม่มาใส่แทน
--   2) ตัวฟังก์ชันในฐานข้อมูลจริงเก็บ body ด้วยตัวจบบรรทัดแบบ CRLF
--      (มาจากไฟล์ต้นฉบับบนเครื่อง Windows) ไฟล์นี้ใช้ LF · เวลาเทียบ md5
--      ให้ถอด \r ออกทั้งสองฝั่งก่อน
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1. ตารางรูปถ่าย
--    กติกาเดียวของทั้งชุด: หนึ่งวัน = หนึ่งรูป และ "ครั้งแรกที่สำเร็จชนะ"
--    จึงไม่มีคอลัมน์ updated_at และไม่มีการเขียนทับ
-- ---------------------------------------------------------------------

create table if not exists public.instrument_snapshot (
  snapshot_date date    not null,
  instrument_id bigint  not null,
  ticker        text    not null,
  name          text    not null,
  category      text    not null,
  theme         text,
  market        text    not null,
  is_active     boolean not null,
  primary key (snapshot_date, instrument_id)
);

create index if not exists instrument_snapshot_by_instrument
  on public.instrument_snapshot using btree (instrument_id, snapshot_date);
create index if not exists instrument_snapshot_by_ticker
  on public.instrument_snapshot using btree (ticker, snapshot_date);

create table if not exists public.universe_def_snapshot (
  snapshot_date date not null,
  universe      text not null,
  label_th      text not null,
  base_category text,
  note          text,
  primary key (snapshot_date, universe)
);

create table if not exists public.universe_member_snapshot (
  snapshot_date date    not null,
  universe      text    not null,
  ticker        text    not null,
  sort_order    integer not null,
  note          text,
  primary key (snapshot_date, universe, ticker)
);

create index if not exists universe_member_snapshot_by_ticker
  on public.universe_member_snapshot using btree (universe, ticker, snapshot_date);

-- ---------------------------------------------------------------------
-- 2. RLS — เปิดในไฟล์ ไม่ใช่กดปุ่มในหน้าเว็บ (กติกา §7)
--    อ่านได้เฉพาะ authenticated · เขียนได้เฉพาะเส้นทางที่ไม่ผ่าน RLS
--    (pg_cron ทำงานในฐานะ postgres) จึงไม่มี policy ฝั่งเขียนโดยตั้งใจ
-- ---------------------------------------------------------------------

alter table public.instrument_snapshot      enable row level security;
alter table public.universe_def_snapshot    enable row level security;
alter table public.universe_member_snapshot enable row level security;

do $policies$
begin
  if not exists (
    select 1 from pg_policies
    where schemaname = 'public' and tablename = 'instrument_snapshot'
      and policyname = 'instrument_snapshot_select'
  ) then
    create policy instrument_snapshot_select
      on public.instrument_snapshot for select to authenticated using (true);
  end if;

  if not exists (
    select 1 from pg_policies
    where schemaname = 'public' and tablename = 'universe_def_snapshot'
      and policyname = 'universe_def_snapshot_select'
  ) then
    create policy universe_def_snapshot_select
      on public.universe_def_snapshot for select to authenticated using (true);
  end if;

  if not exists (
    select 1 from pg_policies
    where schemaname = 'public' and tablename = 'universe_member_snapshot'
      and policyname = 'universe_member_snapshot_select'
  ) then
    create policy universe_member_snapshot_select
      on public.universe_member_snapshot for select to authenticated using (true);
  end if;
end
$policies$;

-- ---------------------------------------------------------------------
-- 3. view เทียบรูปต่อรูป
--    ทั้งสามตัวใช้โครงเดียวกัน: lag() หาวันก่อนหน้าของ "วันที่มีรูป"
--    (ไม่ใช่วันปฏิทิน) แล้ว full join รูปสองวันเข้าหากัน จึงได้สามอาการ
--    added / removed / changed โดยที่ changed แตกเป็นรายฟิลด์
-- ---------------------------------------------------------------------

create or replace view public.instrument_changes with (security_invoker = true) as
 WITH d AS (
         SELECT s.snapshot_date AS cur_date,
            lag(s.snapshot_date) OVER (ORDER BY s.snapshot_date) AS prev_date
           FROM ( SELECT DISTINCT s2.snapshot_date
                   FROM instrument_snapshot s2) s
        ), pair AS (
         SELECT d.cur_date,
            d.prev_date,
            x.instrument_id,
            x.ticker,
            x.in_cur,
            x.in_prev,
            x.c_ticker,
            x.p_ticker,
            x.c_name,
            x.p_name,
            x.c_category,
            x.p_category,
            x.c_theme,
            x.p_theme,
            x.c_market,
            x.p_market,
            x.c_is_active,
            x.p_is_active
           FROM d
             CROSS JOIN LATERAL ( SELECT COALESCE(c.instrument_id, p.instrument_id) AS instrument_id,
                    COALESCE(c.ticker, p.ticker) AS ticker,
                    c.instrument_id IS NOT NULL AS in_cur,
                    p.instrument_id IS NOT NULL AS in_prev,
                    c.ticker AS c_ticker,
                    p.ticker AS p_ticker,
                    c.name AS c_name,
                    p.name AS p_name,
                    c.category AS c_category,
                    p.category AS p_category,
                    c.theme AS c_theme,
                    p.theme AS p_theme,
                    c.market AS c_market,
                    p.market AS p_market,
                    c.is_active AS c_is_active,
                    p.is_active AS p_is_active
                   FROM ( SELECT a.snapshot_date,
                            a.instrument_id,
                            a.ticker,
                            a.name,
                            a.category,
                            a.theme,
                            a.market,
                            a.is_active
                           FROM instrument_snapshot a
                          WHERE a.snapshot_date = d.cur_date) c
                     FULL JOIN ( SELECT b.snapshot_date,
                            b.instrument_id,
                            b.ticker,
                            b.name,
                            b.category,
                            b.theme,
                            b.market,
                            b.is_active
                           FROM instrument_snapshot b
                          WHERE b.snapshot_date = d.prev_date) p ON p.instrument_id = c.instrument_id) x
          WHERE d.prev_date IS NOT NULL
        )
 SELECT r.cur_date AS snapshot_date,
    r.prev_date,
    r.instrument_id,
    r.ticker,
    'added'::text AS change_kind,
    NULL::text AS field,
    NULL::text AS old_value,
    NULL::text AS new_value
   FROM pair r
  WHERE r.in_cur AND NOT r.in_prev
UNION ALL
 SELECT r.cur_date AS snapshot_date,
    r.prev_date,
    r.instrument_id,
    r.ticker,
    'removed'::text AS change_kind,
    NULL::text AS field,
    NULL::text AS old_value,
    NULL::text AS new_value
   FROM pair r
  WHERE r.in_prev AND NOT r.in_cur
UNION ALL
 SELECT r.cur_date AS snapshot_date,
    r.prev_date,
    r.instrument_id,
    r.ticker,
    'changed'::text AS change_kind,
    f.field,
    f.old_value,
    f.new_value
   FROM pair r
     CROSS JOIN LATERAL ( VALUES ('ticker'::text,r.p_ticker,r.c_ticker), ('name'::text,r.p_name,r.c_name), ('category'::text,r.p_category,r.c_category), ('theme'::text,r.p_theme,r.c_theme), ('market'::text,r.p_market,r.c_market), ('is_active'::text,r.p_is_active::text,r.c_is_active::text)) f(field, old_value, new_value)
  WHERE r.in_cur AND r.in_prev AND f.old_value IS DISTINCT FROM f.new_value;

create or replace view public.universe_def_changes with (security_invoker = true) as
 WITH d AS (
         SELECT s.snapshot_date AS cur_date,
            lag(s.snapshot_date) OVER (ORDER BY s.snapshot_date) AS prev_date
           FROM ( SELECT DISTINCT s2.snapshot_date
                   FROM universe_def_snapshot s2) s
        ), pair AS (
         SELECT d.cur_date,
            d.prev_date,
            x.universe,
            x.in_cur,
            x.in_prev,
            x.c_label_th,
            x.p_label_th,
            x.c_base_category,
            x.p_base_category,
            x.c_note,
            x.p_note
           FROM d
             CROSS JOIN LATERAL ( SELECT COALESCE(c.universe, p.universe) AS universe,
                    c.universe IS NOT NULL AS in_cur,
                    p.universe IS NOT NULL AS in_prev,
                    c.label_th AS c_label_th,
                    p.label_th AS p_label_th,
                    c.base_category AS c_base_category,
                    p.base_category AS p_base_category,
                    c.note AS c_note,
                    p.note AS p_note
                   FROM ( SELECT a.snapshot_date,
                            a.universe,
                            a.label_th,
                            a.base_category,
                            a.note
                           FROM universe_def_snapshot a
                          WHERE a.snapshot_date = d.cur_date) c
                     FULL JOIN ( SELECT b.snapshot_date,
                            b.universe,
                            b.label_th,
                            b.base_category,
                            b.note
                           FROM universe_def_snapshot b
                          WHERE b.snapshot_date = d.prev_date) p ON p.universe = c.universe) x
          WHERE d.prev_date IS NOT NULL
        )
 SELECT r.cur_date AS snapshot_date,
    r.prev_date,
    r.universe,
    'added'::text AS change_kind,
    NULL::text AS field,
    NULL::text AS old_value,
    NULL::text AS new_value
   FROM pair r
  WHERE r.in_cur AND NOT r.in_prev
UNION ALL
 SELECT r.cur_date AS snapshot_date,
    r.prev_date,
    r.universe,
    'removed'::text AS change_kind,
    NULL::text AS field,
    NULL::text AS old_value,
    NULL::text AS new_value
   FROM pair r
  WHERE r.in_prev AND NOT r.in_cur
UNION ALL
 SELECT r.cur_date AS snapshot_date,
    r.prev_date,
    r.universe,
    'changed'::text AS change_kind,
    f.field,
    f.old_value,
    f.new_value
   FROM pair r
     CROSS JOIN LATERAL ( VALUES ('label_th'::text,r.p_label_th,r.c_label_th), ('base_category'::text,r.p_base_category,r.c_base_category), ('note'::text,r.p_note,r.c_note)) f(field, old_value, new_value)
  WHERE r.in_cur AND r.in_prev AND f.old_value IS DISTINCT FROM f.new_value;

create or replace view public.universe_member_changes with (security_invoker = true) as
 WITH d AS (
         SELECT s.snapshot_date AS cur_date,
            lag(s.snapshot_date) OVER (ORDER BY s.snapshot_date) AS prev_date
           FROM ( SELECT DISTINCT s2.snapshot_date
                   FROM universe_member_snapshot s2) s
        ), pair AS (
         SELECT d.cur_date,
            d.prev_date,
            x.universe,
            x.ticker,
            x.in_cur,
            x.in_prev,
            x.c_sort_order,
            x.p_sort_order,
            x.c_note,
            x.p_note
           FROM d
             CROSS JOIN LATERAL ( SELECT COALESCE(c.universe, p.universe) AS universe,
                    COALESCE(c.ticker, p.ticker) AS ticker,
                    c.ticker IS NOT NULL AS in_cur,
                    p.ticker IS NOT NULL AS in_prev,
                    c.sort_order AS c_sort_order,
                    p.sort_order AS p_sort_order,
                    c.note AS c_note,
                    p.note AS p_note
                   FROM ( SELECT a.snapshot_date,
                            a.universe,
                            a.ticker,
                            a.sort_order,
                            a.note
                           FROM universe_member_snapshot a
                          WHERE a.snapshot_date = d.cur_date) c
                     FULL JOIN ( SELECT b.snapshot_date,
                            b.universe,
                            b.ticker,
                            b.sort_order,
                            b.note
                           FROM universe_member_snapshot b
                          WHERE b.snapshot_date = d.prev_date) p ON p.universe = c.universe AND p.ticker = c.ticker) x
          WHERE d.prev_date IS NOT NULL
        )
 SELECT r.cur_date AS snapshot_date,
    r.prev_date,
    r.universe,
    r.ticker,
    'added'::text AS change_kind,
    NULL::text AS field,
    NULL::text AS old_value,
    NULL::text AS new_value
   FROM pair r
  WHERE r.in_cur AND NOT r.in_prev
UNION ALL
 SELECT r.cur_date AS snapshot_date,
    r.prev_date,
    r.universe,
    r.ticker,
    'removed'::text AS change_kind,
    NULL::text AS field,
    NULL::text AS old_value,
    NULL::text AS new_value
   FROM pair r
  WHERE r.in_prev AND NOT r.in_cur
UNION ALL
 SELECT r.cur_date AS snapshot_date,
    r.prev_date,
    r.universe,
    r.ticker,
    'changed'::text AS change_kind,
    f.field,
    f.old_value,
    f.new_value
   FROM pair r
     CROSS JOIN LATERAL ( VALUES ('sort_order'::text,r.p_sort_order::text,r.c_sort_order::text), ('note'::text,r.p_note,r.c_note)) f(field, old_value, new_value)
  WHERE r.in_cur AND r.in_prev AND f.old_value IS DISTINCT FROM f.new_value;

-- รวมสามมุมเป็นมุมเดียวสำหรับคนอ่าน — คีย์ถูกทำให้เป็นข้อความเดียวกันทุกแถว
create or replace view public.membership_changes with (security_invoker = true) as
 SELECT v.snapshot_date,
    v.prev_date,
    'instrument'::text AS subject,
    v.ticker AS key,
    v.change_kind,
    v.field,
    v.old_value,
    v.new_value
   FROM instrument_changes v
UNION ALL
 SELECT v.snapshot_date,
    v.prev_date,
    'universe_def'::text AS subject,
    v.universe AS key,
    v.change_kind,
    v.field,
    v.old_value,
    v.new_value
   FROM universe_def_changes v
UNION ALL
 SELECT v.snapshot_date,
    v.prev_date,
    'universe_member'::text AS subject,
    (v.universe || ' / '::text) || v.ticker AS key,
    v.change_kind,
    v.field,
    v.old_value,
    v.new_value
   FROM universe_member_changes v;

-- ---------------------------------------------------------------------
-- 4. ฟังก์ชันถ่ายรูป
--    มีด่านสองชั้นที่เป็นหัวใจของมัน อย่าถอด:
--      ด่าน 1 · ทะเบียนว่าง = ความผิดปกติ ไม่ใช่สถานะที่ควรบันทึก
--      ด่าน 2 · ครั้งแรกที่สำเร็จชนะ ไม่เขียนทับรูปของวันเดิม
--    ทั้งสองข้อแก้คืนไม่ได้ถ้าเผลอบันทึกผิดไปแล้ว เพราะด่าน 2 จะกัน
--    การถ่ายซ้ำของวันนั้นไปตลอด
-- ---------------------------------------------------------------------

create or replace function public.snapshot_membership(p_date date default null::date)
returns table(snapshot_date date, created boolean, n_instruments integer, n_universes integer, n_members integer, reason text)
language plpgsql
set search_path to 'public', 'pg_temp'
as $fn$
declare
  v_d   date;
  v_ni  int := 0;
  v_nu  int := 0;
  v_nm  int := 0;
  v_src int;
begin
  v_d := coalesce(p_date, current_date);

  -- ด่านที่ 1 · ถ้าทะเบียนว่าง แปลว่ามีอะไรผิดปกติ ไม่ใช่ว่าวันนี้ไม่มีกอง
  -- ถ่ายรูปของว่างลงไปคือการบันทึกความจริงที่ผิด ซึ่งแก้คืนไม่ได้เพราะ
  -- กติกาครั้งแรกชนะจะกันการถ่ายซ้ำของวันนั้นไปตลอด
  select count(*)::int into v_src from public.instruments;
  if v_src = 0 then
    return query select v_d, false, 0, 0, 0,
      'ไม่ถ่าย — ตาราง instruments ว่างเปล่า (ผิดปกติ ไม่ใช่สถานะที่ควรบันทึก)'::text;
    return;
  end if;

  -- ด่านที่ 2 · ครั้งแรกที่สำเร็จชนะ
  if exists (select 1 from public.instrument_snapshot      s where s.snapshot_date = v_d)
  or exists (select 1 from public.universe_def_snapshot    s where s.snapshot_date = v_d)
  or exists (select 1 from public.universe_member_snapshot s where s.snapshot_date = v_d) then
    select count(*)::int into v_ni
      from public.instrument_snapshot      s where s.snapshot_date = v_d;
    select count(*)::int into v_nu
      from public.universe_def_snapshot    s where s.snapshot_date = v_d;
    select count(*)::int into v_nm
      from public.universe_member_snapshot s where s.snapshot_date = v_d;
    return query select v_d, false, v_ni, v_nu, v_nm,
      format('มีรูปของ %s อยู่แล้ว — ไม่เขียนทับ', v_d)::text;
    return;
  end if;

  insert into public.instrument_snapshot
    (snapshot_date, instrument_id, ticker, name, category, theme, market, is_active)
  select v_d, i.id, i.ticker, i.name, i.category, i.theme, i.market, i.is_active
  from public.instruments i;
  get diagnostics v_ni = row_count;

  insert into public.universe_def_snapshot
    (snapshot_date, universe, label_th, base_category, note)
  select v_d, d.universe, d.label_th, d.base_category, d.note
  from public.universe_def d;
  get diagnostics v_nu = row_count;

  insert into public.universe_member_snapshot
    (snapshot_date, universe, ticker, sort_order, note)
  select v_d, m.universe, m.ticker, m.sort_order, m.note
  from public.universe_member m;
  get diagnostics v_nm = row_count;

  return query select v_d, true, v_ni, v_nu, v_nm,
    format('ถ่ายแล้ว — %s กอง · %s universe · %s สมาชิกที่ระบุชื่อ',
           v_ni, v_nu, v_nm)::text;
end
$fn$;

commit;

-- ---------------------------------------------------------------------
-- 5. ตารางเวลา — อยู่นอก transaction เพราะ cron.schedule ของ pg_cron
--    เขียนลงฐานข้อมูลของตัวเอง · cron.schedule ที่ระบุชื่องาน = upsert
--    ตามชื่อ จึงรันซ้ำได้ ไม่เกิดงานซ้อน
--
--    ⚠️ ห้ามครอบคำสั่งนี้ด้วยด่านเช็คว่ามี pg_cron ไหม — ลองแล้วเมื่อ
--    2 ธ.ค. และมันผิด: เครื่องทดสอบจะข้ามการตั้งเวลาไปเงียบ ๆ ทำให้ไฟล์
--    ทำงานคนละอย่างกับบนของจริง ซึ่งแปลว่าสิ่งที่ทดสอบไม่ใช่สิ่งที่ส่ง
--    วิธีที่ถูกคือให้ฝั่งเครื่องทดสอบสตับ cron.schedule ไว้ในสกีมาของมันเอง
--    (ฟิกซ์เจอร์ของรอบนี้ทำไว้แล้ว) แล้วไฟล์นี้รันได้ทั้งไฟล์โดยไม่ต้องแก้
-- ---------------------------------------------------------------------

select cron.schedule(
  'daily-membership-snapshot',
  '20 1 * * *',
  'select public.snapshot_membership()'
);

-- ---------------------------------------------------------------------
-- 6. ถ่ายรูปใบแรกทันที
--    ไฟล์ต้นฉบับจบด้วยบรรทัดนี้ เพื่อไม่ต้องรอ cron รอบแรกของวันถัดไป
--    **ปลอดภัยที่จะรันซ้ำ** เพราะด่าน "ครั้งแรกชนะ" ของฟังก์ชันจะคืน
--    created = false แล้วไม่เขียนอะไรเลยถ้าวันนี้มีรูปอยู่แล้ว
--    (บนฐานข้อมูลจริง pg_cron ถ่ายไปแล้วทุกวันตั้งแต่ 18 พ.ย.)
-- ---------------------------------------------------------------------

select * from public.snapshot_membership();

-- =====================================================================
-- คำสั่งตรวจหลังรัน — ลอกไปวางทีละข้อใน SQL Editor
-- ของจริงวัดเมื่อ 2 ธ.ค. 2026 ได้ค่าตามที่เขียนกำกับไว้
-- =====================================================================
--
-- ข้อ 1 · มีของครบ 9 ชิ้นไหม (ต้องได้ 3 / 4 / 1 / 1)
--   select
--     (select count(*) from information_schema.tables
--        where table_schema='public' and table_type='BASE TABLE'
--          and table_name in ('instrument_snapshot','universe_def_snapshot','universe_member_snapshot')) as ตาราง,
--     (select count(*) from information_schema.views
--        where table_schema='public'
--          and table_name in ('instrument_changes','universe_def_changes','universe_member_changes','membership_changes')) as view,
--     (select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
--        where n.nspname='public' and p.proname='snapshot_membership') as ฟังก์ชัน,
--     (select count(*) from cron.job where jobname='daily-membership-snapshot') as cron;
--
-- ข้อ 2 · RLS เปิดครบสามตาราง และมี policy อ่านของ authenticated ครบสามตัว
--   select c.relname, c.relrowsecurity,
--          (select count(*) from pg_policies p
--             where p.schemaname='public' and p.tablename=c.relname) as policies
--   from pg_class c join pg_namespace n on n.oid=c.relnamespace
--   where n.nspname='public'
--     and c.relname in ('instrument_snapshot','universe_def_snapshot','universe_member_snapshot');
--
-- ข้อ 3 · นิยามตรงกับที่ไฟล์นี้ตั้งใจไว้ไหม (เทียบ md5 หลังถอด \r)
--   ค่าที่วัดจากฐานข้อมูลจริง (PostgreSQL 17.6) เมื่อ 2 ธ.ค. 2026:
--     view:instrument_changes       85b7962665f9b2098ff6021270ebb955  (3606 ตัวอักษร)
--     view:universe_def_changes     8d2f094e0d94d5190085228c7a7d69bb  (2722)
--     view:universe_member_changes  1028d9e99ae891eb6370c9bc37d7bc8d  (2660)
--     view:membership_changes       db0b702665d127eeefb5689c34647782  (643)
--     func:snapshot_membership      f4edda5b0ed632f2d8f622601805af23  (2248)
--   ⚠️ ค่าชุดนี้เป็นของ PostgreSQL 17 · เครื่องทดสอบรุ่นอื่นอาจ normalize
--      ข้อความต่างกันโดยที่ความหมายเท่ากัน ถ้า md5 ไม่ตรงให้ดู diff ก่อนสรุปว่าผิด
--
--   select 'view:'||c.relname as obj,
--          md5(replace(pg_get_viewdef(c.oid, true), E'\r','')) as md5,
--          length(replace(pg_get_viewdef(c.oid, true), E'\r','')) as len
--   from pg_class c join pg_namespace n on n.oid=c.relnamespace
--   where n.nspname='public'
--     and c.relname in ('instrument_changes','universe_def_changes',
--                       'universe_member_changes','membership_changes')
--   union all
--   select 'func:'||p.proname, md5(replace(p.prosrc, E'\r','')), length(replace(p.prosrc, E'\r',''))
--   from pg_proc p join pg_namespace n on n.oid=p.pronamespace
--   where n.nspname='public' and p.proname='snapshot_membership'
--   order by 1;
--
-- ข้อ 4 · ด่าน "ครั้งแรกชนะ" ยังทำงาน — เรียกซ้ำของวันที่มีรูปแล้ว
--         ต้องได้ created = false และข้อความว่าไม่เขียนทับ
--   select * from public.snapshot_membership((select max(snapshot_date) from public.instrument_snapshot));
--
-- ข้อ 5 · ประวัติลึกแค่ไหนแล้ว และมีวันไหนขาดหายไหม
--   select min(snapshot_date), max(snapshot_date), count(distinct snapshot_date)
--   from public.instrument_snapshot;
--
-- ข้อ 6 · ตารางเวลายังตั้งถูก (ต้องได้ 20 1 * * * และคำสั่งเรียกฟังก์ชัน)
--   select jobname, schedule, command, active from cron.job
--   where jobname='daily-membership-snapshot';
-- =====================================================================
