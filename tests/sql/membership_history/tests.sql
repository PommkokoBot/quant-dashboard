-- เทสต์ของรอบประวัติสมาชิกรายวัน
-- รันต่อจากไฟล์จริง (ซึ่งถ่ายรูปของ current_date ไว้แล้วหนึ่งใบ)
-- ทุกข้อ assert ด้วย raise exception · ON_ERROR_STOP ทำให้ล้มทั้งไฟล์เมื่อแดง
\set ON_ERROR_STOP on

create or replace function test_assert(cond boolean, msg text) returns void
language plpgsql as $$
begin
  if cond is not true then
    raise exception 'FAIL: %', msg;
  end if;
  raise notice 'ok: %', msg;
end $$;

-- ===== T1 · รูปใบแรกตรงกับของจริงทุกตาราง =====
do $$
declare d date := current_date;
begin
  perform test_assert(
    (select count(*) from public.instrument_snapshot s where s.snapshot_date = d)
    = (select count(*) from public.instruments), 'T1a instrument_snapshot นับเท่า instruments');
  perform test_assert(
    (select count(*) from public.universe_def_snapshot s where s.snapshot_date = d)
    = (select count(*) from public.universe_def), 'T1b universe_def_snapshot นับเท่าของจริง');
  perform test_assert(
    (select count(*) from public.universe_member_snapshot s where s.snapshot_date = d)
    = (select count(*) from public.universe_member), 'T1c universe_member_snapshot นับเท่าของจริง');
  -- ไม่ใช่แค่จำนวน · ทุกค่าในทุกคอลัมน์ต้องตรง (null ต้องตรงตำแหน่งด้วย)
  perform test_assert(not exists (
      select 1 from public.instruments i
      full join (select * from public.instrument_snapshot s where s.snapshot_date = d) s
        on s.instrument_id = i.id
      where (i.id, i.ticker, i.name, i.category, i.market, i.is_active)
            is distinct from
            (s.instrument_id, s.ticker, s.name, s.category, s.market, s.is_active)
         or i.theme is distinct from s.theme
    ), 'T1d ทุกคอลัมน์ของ instruments ตรงกับรูป รวมถึง theme ที่เป็น null');
  perform test_assert(
    (select count(*) from public.instrument_snapshot s where s.snapshot_date = d and s.is_active) = 93,
    'T1e รูปเก็บทั้งที่ปิดใช้งาน · active = 93 จาก 94');
end $$;

-- ===== T2 · ถ่ายซ้ำวันเดิมไม่เขียนทับ =====
do $$
declare r record; n_before int;
begin
  select count(*) into n_before from public.instrument_snapshot;
  select * into r from public.snapshot_membership();
  perform test_assert(r.created = false, 'T2a ถ่ายซ้ำวันเดิมได้ created = false');
  perform test_assert(r.n_instruments = 94, 'T2b รายงานจำนวนของรูปที่มีอยู่ ไม่ใช่ 0');
  perform test_assert(r.reason like 'มีรูปของ%', 'T2c บอกเหตุผลว่ามีรูปแล้ว');
  perform test_assert((select count(*) from public.instrument_snapshot) = n_before,
    'T2d ไม่มีแถวเพิ่มจากการถ่ายซ้ำ');
end $$;

-- ===== T3 · รูปใบแรกไม่ออกใน view (ไม่มีอะไรให้เทียบ) =====
do $$
begin
  perform test_assert((select count(*) from public.membership_changes) = 0,
    'T3 รูปใบแรกไม่ถูกอ่านเป็น "เพิ่ม 94 กองพร้อมกัน"');
end $$;

-- ===== T4 · เปลี่ยนของจริง 9 อย่าง แล้วถ่ายใบที่สอง =====
update public.instruments set is_active = false where ticker = 'SPY';
update public.instruments set theme = 'US Mega Cap Growth' where ticker = 'QQQ';
update public.instruments set theme = null where ticker = 'PAWZ';
insert into public.instruments (ticker, name, category, theme, market, is_active)
  values ('TEST1','กองทดสอบ','thematic','Test Theme','US',true);
delete from public.instruments where ticker = 'VEGN';
update public.universe_def set base_category = 'bond' where universe = 'broad_market';
delete from public.universe_member where universe = 'broad_market' and ticker = 'VNQ';
update public.universe_member set sort_order = 9 where universe = 'asset_class' and ticker = 'DBC';
insert into public.universe_member (universe, ticker, sort_order, note)
  values ('asset_class','GLD',7,'ของทดสอบ');

select * from public.snapshot_membership(current_date + 1);

do $$
declare d2 date := current_date + 1;
begin
  perform test_assert((select count(*) from public.membership_changes c where c.snapshot_date = d2) = 9,
    'T4a เจอการเปลี่ยนแปลงพอดี 9 อย่าง ไม่ขาดไม่เกิน');

  -- instrument: added / removed / changed สามชนิด
  perform test_assert(exists (select 1 from public.instrument_changes c
      where c.snapshot_date = d2 and c.ticker = 'TEST1' and c.change_kind = 'added'),
    'T4b กองใหม่ขึ้นเป็น added');
  perform test_assert(exists (select 1 from public.instrument_changes c
      where c.snapshot_date = d2 and c.ticker = 'VEGN' and c.change_kind = 'removed'),
    'T4c กองที่หายออกจากทะเบียนขึ้นเป็น removed (สิ่งที่ lag() ล้วนมองไม่เห็น)');
  perform test_assert(exists (select 1 from public.instrument_changes c
      where c.snapshot_date = d2 and c.ticker = 'SPY' and c.change_kind = 'changed'
        and c.field = 'is_active' and c.old_value = 'true' and c.new_value = 'false'),
    'T4d ปิดใช้งานขึ้นเป็น changed is_active พร้อมค่าเก่า/ใหม่');
  perform test_assert(exists (select 1 from public.instrument_changes c
      where c.snapshot_date = d2 and c.ticker = 'QQQ' and c.field = 'theme'
        and c.old_value = 'US Large Cap Growth' and c.new_value = 'US Mega Cap Growth'),
    'T4e เปลี่ยน theme ขึ้นพร้อมค่าทั้งสองฝั่ง');
  perform test_assert(exists (select 1 from public.instrument_changes c
      where c.snapshot_date = d2 and c.ticker = 'PAWZ' and c.field = 'theme'
        and c.old_value = 'Pet Care' and c.new_value is null),
    'T4f เปลี่ยนค่าเป็น null ก็จับได้ (is distinct from ไม่ใช่ <>)');
  perform test_assert((select count(*) from public.instrument_changes c
      where c.snapshot_date = d2) = 5,
    'T4g ฝั่ง instrument ได้ 5 แถว · 89 กองที่ไม่เปลี่ยนไม่โผล่มา');

  -- universe_def
  perform test_assert(exists (select 1 from public.universe_def_changes c
      where c.snapshot_date = d2 and c.universe = 'broad_market' and c.field = 'base_category'
        and c.old_value = 'broad_market' and c.new_value = 'bond'),
    'T4h base_category ที่เปลี่ยนถูกจับ (เหตุผลที่ตารางที่สามต้องถ่ายด้วย)');
  perform test_assert((select count(*) from public.universe_def_changes c
      where c.snapshot_date = d2) = 1, 'T4i ฝั่ง universe_def ได้ 1 แถว');

  -- universe_member
  perform test_assert(exists (select 1 from public.universe_member_changes c
      where c.snapshot_date = d2 and c.universe = 'broad_market' and c.ticker = 'VNQ'
        and c.change_kind = 'removed'), 'T4j สมาชิกที่ถูกถอดขึ้นเป็น removed');
  perform test_assert(exists (select 1 from public.universe_member_changes c
      where c.snapshot_date = d2 and c.ticker = 'DBC' and c.field = 'sort_order'
        and c.old_value = '6' and c.new_value = '9'), 'T4k sort_order ที่เปลี่ยนถูกจับ');
  perform test_assert(exists (select 1 from public.universe_member_changes c
      where c.snapshot_date = d2 and c.ticker = 'GLD' and c.change_kind = 'added'),
    'T4l สมาชิกใหม่ขึ้นเป็น added');
  perform test_assert((select count(*) from public.universe_member_changes c
      where c.snapshot_date = d2) = 3, 'T4m ฝั่ง universe_member ได้ 3 แถว');

  -- subject/key ของ view รวม
  perform test_assert(exists (select 1 from public.membership_changes c
      where c.snapshot_date = d2 and c.subject = 'universe_member' and c.key = 'broad_market / VNQ'),
    'T4n view รวมบอกได้ว่าเปลี่ยนที่ตารางไหน ตัวไหน');
end $$;

-- ===== T5 · วันที่ไม่มีอะไรเปลี่ยน ต้องไม่ออกแถวเลย =====
select * from public.snapshot_membership(current_date + 2);
do $$
begin
  perform test_assert((select count(*) from public.membership_changes c
      where c.snapshot_date = current_date + 2) = 0,
    'T5 วันที่ทะเบียนนิ่ง ไม่มีแถวใน view');
end $$;

-- ===== T6 · ข้ามวัน: การเปลี่ยนแปลงไม่หายไปถ้า cron ขาดวัน =====
-- เทียบ "รูปใบก่อนหน้า" ไม่ใช่ "ปฏิทินลบหนึ่ง" · ใบนี้ห่างจากใบก่อน 5 วัน
update public.instruments set category = 'us_sector' where ticker = 'TEST1';
select * from public.snapshot_membership(current_date + 7);
do $$
begin
  perform test_assert(exists (select 1 from public.instrument_changes c
      where c.snapshot_date = current_date + 7 and c.prev_date = current_date + 2
        and c.ticker = 'TEST1' and c.field = 'category'),
    'T6 รูปที่ห่างกัน 5 วันยังเทียบกับใบก่อนหน้าที่มีจริง การเปลี่ยนแปลงไม่หาย');
end $$;

-- ===== T7 · ประกอบรายชื่อของวันในอดีตจากประวัติล้วน =====
-- ใช้ตรรกะของข้อ 7.4 ในไฟล์ กับรูปของวันแรก ซึ่งตอนนั้นยังไม่มีการเปลี่ยนแปลงใด
-- ต้องได้ชุดเดียวกับที่ universe_tickers() ตอบ "ก่อน" ที่เราจะไปแก้ทะเบียนใน T4
-- (ตอนนี้ของจริงเปลี่ยนไปแล้ว จึงเป็นการพิสูจน์ว่าประวัติไม่ได้ยืมอะไรจากวันนี้)
do $$
declare v_hist text; v_expect text;
begin
  with p as (select current_date as d)
  select string_agg(t.ticker, ',' order by t.ticker) into v_hist from (
    select s.ticker
    from p
    join public.universe_def_snapshot g on g.snapshot_date = p.d and g.universe = 'broad_market'
    join public.instrument_snapshot   s on s.snapshot_date = p.d and s.is_active
                                       and s.category = g.base_category
    left join public.universe_member_snapshot m on m.snapshot_date = p.d
                                       and m.universe = g.universe and m.ticker = s.ticker
    union
    select s.ticker
    from p
    join public.universe_member_snapshot m on m.snapshot_date = p.d and m.universe = 'broad_market'
    join public.instrument_snapshot      s on s.snapshot_date = p.d and s.is_active
                                          and s.ticker = m.ticker
  ) t;
  -- รายชื่อที่ถูกต้องของวันแรก: 16 broad_market + IEF + VNQ = 18 ตัว
  v_expect := 'ACWI,DIA,EEM,EFA,EWJ,EWT,EWU,EWY,IEF,INDA,IWM,MCHI,QQQ,SPY,THD,VGK,VNQ,VT';
  perform test_assert(v_hist = v_expect,
    format('T7a รายชื่อ broad_market ของวันแรกประกอบจากประวัติได้ตรง · ได้ [%s]', v_hist));

  -- และของจริงวันนี้ต่างออกไปแล้ว เพราะ T4 ปิด SPY · เปลี่ยน base_category · ถอด VNQ
  select string_agg(u.ticker, ',' order by u.ticker) into v_expect
  from public.universe_tickers('broad_market') u;
  perform test_assert(v_hist is distinct from v_expect,
    'T7b ประวัติไม่เท่ากับของจริงวันนี้ = ประวัติไม่ได้ยืมรายชื่อของวันนี้มาตอบ');
end $$;

-- ===== T8 · RLS · authenticated อ่านได้ · anon อ่านไม่ได้ =====
grant usage on schema public to anon, authenticated;
grant select on public.instrument_snapshot, public.universe_def_snapshot,
                public.universe_member_snapshot to anon, authenticated;
grant select on public.instrument_changes, public.universe_def_changes,
                public.universe_member_changes, public.membership_changes to anon, authenticated;
do $$
declare n_auth int; n_anon int;
begin
  set local role authenticated;
  select count(*) into n_auth from public.instrument_snapshot;
  reset role;
  set local role anon;
  select count(*) into n_anon from public.instrument_snapshot;
  reset role;
  perform test_assert(n_auth > 0, format('T8a authenticated อ่านรูปได้ (%s แถว)', n_auth));
  perform test_assert(n_anon = 0, format('T8b anon อ่านไม่ได้แม้มี grant (ได้ %s แถว)', n_anon));
end $$;
do $$
declare n_anon int;
begin
  set local role anon;
  select count(*) into n_anon from public.membership_changes;
  reset role;
  perform test_assert(n_anon = 0,
    format('T8c view ก็กันด้วย security_invoker ไม่ใช่ประตูหลัง (anon ได้ %s แถว)', n_anon));
end $$;
do $$
begin
  set local role authenticated;
  begin
    insert into public.instrument_snapshot
      (snapshot_date, instrument_id, ticker, name, category, market, is_active)
      values (current_date + 99, 999999, 'HACKED', 'x', 'x', 'US', true);
    reset role;
    raise exception 'FAIL: T8d authenticated เขียนรูปได้ ซึ่งต้องเขียนไม่ได้';
  exception when insufficient_privilege then
    reset role;
    raise notice 'ok: T8d authenticated เขียนไม่ได้ (RLS ไม่มี policy ให้เขียน)';
  end;
end $$;

-- ===== T9 · ด่านทะเบียนว่าง =====
do $$
declare r record; n_before int;
begin
  select count(*) into n_before from public.instrument_snapshot;
  create temp table _keep as select * from public.instruments;
  delete from public.universe_member;
  delete from public.instruments;
  select * into r from public.snapshot_membership(current_date + 30);
  perform test_assert(r.created = false, 'T9a ทะเบียนว่างแล้วไม่ถ่าย');
  perform test_assert(r.reason like 'ไม่ถ่าย%', 'T9b บอกเหตุผลว่าไม่ถ่ายเพราะอะไร');
  perform test_assert((select count(*) from public.instrument_snapshot) = n_before,
    'T9c ไม่มีรูปว่างถูกบันทึกลงไป');
end $$;

-- ===== T10 · cron =====
do $$
begin
  perform test_assert(exists (select 1 from cron.job j
      where j.jobname = 'daily-membership-snapshot' and j.schedule = '20 1 * * *'
        and j.command = 'select public.snapshot_membership()'),
    'T10a งาน cron ชื่อ/เวลา/คำสั่ง ถูกตั้งตามที่เคาะ (01:20 UTC)');
  perform test_assert((select count(*) from cron.job) = 6,
    'T10b มี 6 งาน · ไม่ได้ทับงานเดิมของใคร');
end $$;

\echo '=== ทุกข้อผ่าน ==='
