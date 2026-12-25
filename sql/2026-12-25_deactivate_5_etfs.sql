-- =====================================================================
-- รอบ A (25 ธ.ค. 2026): ปิดใช้งาน 5 กองที่ซ้ำกับกองที่เก็บไว้
--   FIW  (ซ้ำ PHO)   · HACK (ซ้ำ CIBR) · BOTZ (ซ้ำ ROBO)
--   CRBN (ซ้ำ ACWI/VT) · GSG (ซ้ำ DBC)
--
-- ทำอะไร: เปลี่ยน instruments.is_active จาก true เป็น false ห้าแถว — แค่นั้น
-- ไม่ทำอะไร: ไม่ลบแถวใด ๆ · ราคาเก่า (ohlcv_daily) ประวัติการจัดกลุ่ม
--            และ fetch_log อยู่ครบ · เปิดคืนได้ด้วย update กลับเป็น true
--            (เปิดคืนแล้วต้องรัน fetch_prices.py --full-history --ticker XXX
--             หนึ่งครั้ง เพราะรอบปกติย้อนแค่ 10 วัน จะเหลือช่องว่าง)
--
-- วิธีรัน: วางทั้งไฟล์ใน Supabase SQL Editor แล้ว Run · รันซ้ำได้ทั้งไฟล์
-- ⛔ ห้ามรันช่วง 10:45-15:45 น. เวลาไทย — ตัวสร้างแผ่น fact ทำงาน 11:00-15:30
--    ไฟล์จะปฏิเสธเองถ้ารันในช่วงนั้น (ไม่มีอะไรเปลี่ยน)
--
-- ผลที่วัดไว้ก่อนรัน (ข้อมูลถึง 23 ธ.ค. · rounds-11 §8.47):
--   กองที่ใช้งาน 93 → 88 · Breadth ล่าสุด 32.26% → 31.82%
--   Low − High Beta เปอร์เซ็นไทล์ 22.6 → 22.9
--   ฟังก์ชันที่คำนวณประวัติใหม่ทุกครั้ง (breadth_series, pair_spreads)
--   จะขยับย้อนหลังตาม · แผ่น fact และบทสรุปที่ตรึงไว้แล้วไม่เปลี่ยน
-- =====================================================================

begin;

do $$
declare
  c_tickers constant text[] := array['FIW','HACK','BOTZ','CRBN','GSG'];
  -- ใช้ทดสอบในแซนด์บ็อกซ์เท่านั้น (set qd.now_override = '...') · บนเครื่องจริงไม่มีค่านี้
  v_now     timestamptz := coalesce(nullif(current_setting('qd.now_override', true), '')::timestamptz, now());
  v_bkk     time := (v_now at time zone 'Asia/Bangkok')::time;
  v_found   int;
  v_before  int;
  v_after   int;
  v_changed int;
  v_n_ac    int;
begin
  -- ด่าน 1: ช่วงเวลาที่ตัวสร้างแผ่น fact ทำงาน
  if v_bkk >= time '10:45' and v_bkk < time '15:45' then
    raise exception 'ตอนนี้ % น. (เวลาไทย) อยู่ในช่วง 10:45-15:45 ที่ตัวสร้างแผ่น fact ทำงาน — ยังไม่ได้เปลี่ยนอะไร กรุณารันใหม่หลัง 15:45 น.',
      to_char(v_bkk, 'HH24:MI');
  end if;

  -- ด่าน 2: ต้องเจอครบทั้ง 5 ตัว (กันพิมพ์ผิด หรือมีคนเปลี่ยนตัวย่อไปแล้ว)
  select count(*) into v_found from public.instruments where ticker = any(c_tickers);
  if v_found <> cardinality(c_tickers) then
    raise exception 'เจอในทะเบียนแค่ % จาก % ตัว — ยังไม่ได้เปลี่ยนอะไร', v_found, cardinality(c_tickers);
  end if;

  -- ด่าน 3: ห้ามปิดกองที่เป็นสมาชิกระบุชื่อของ universe ใด (เช่น 6 ตัวของ asset_class)
  if exists (select 1 from public.universe_member m where m.ticker = any(c_tickers)) then
    raise exception 'มีกองในรายการที่เป็นสมาชิกระบุชื่อของ universe — ยังไม่ได้เปลี่ยนอะไร';
  end if;

  select count(*) into v_before from public.instruments_active;

  update public.instruments
     set is_active = false
   where ticker = any(c_tickers)
     and is_active;
  get diagnostics v_changed = row_count;

  select count(*) into v_after from public.instruments_active;

  -- ตรวจหลังเปลี่ยน (ไม่ผ่าน = ย้อนทั้งหมด)
  if v_after <> v_before - v_changed then
    raise exception 'จำนวนกองที่ใช้งานไม่ตรง: ก่อน % · ปิด % · หลัง %', v_before, v_changed, v_after;
  end if;
  if exists (select 1 from public.instruments_active where ticker = any(c_tickers)) then
    raise exception 'ยังมีกองในรายการที่เปิดใช้งานอยู่';
  end if;
  if not exists (select 1 from public.instruments_active where ticker = 'SPY') then
    raise exception 'SPY ไม่อยู่ในกองที่ใช้งาน — ผิดปกติ';
  end if;
  select count(*) into v_n_ac from public.universe_tickers('asset_class');
  if v_n_ac <> 6 then
    raise exception 'universe asset_class เหลือ % ตัว (ต้องเป็น 6)', v_n_ac;
  end if;

  raise notice 'ปิดใช้งาน % กอง (0 = เคยปิดไว้แล้ว) · กองที่ใช้งาน % → %', v_changed, v_before, v_after;
end
$$;

commit;

-- =====================================================================
-- คำสั่งตรวจหลังรัน (รันทีละข้อ · ค่าที่ควรได้อยู่ในวงเล็บ)
-- =====================================================================
-- (ก) จำนวนกองที่ใช้งาน  (88)
--   select count(*) from public.instruments_active;
--
-- (ข) กองที่ปิดอยู่ทั้งหมด  (6 แถว: BOTZ CRBN FIW GSG HACK IAU)
--   select ticker, category from public.instruments where not is_active order by ticker;
--
-- (ค) ราคาเก่ายังอยู่ครบ  (5 แถว ทุกแถว n > 0)
--   select i.ticker, count(o.*) n, max(o.date) last_bar
--   from public.instruments i left join public.ohlcv_daily o on o.instrument_id = i.id
--   where i.ticker in ('FIW','HACK','BOTZ','CRBN','GSG') group by i.ticker order by 1;
--
-- (ง) universe  (asset_class 6 · broad_market 18)
--   select 'asset_class' u, count(*) from public.universe_tickers('asset_class')
--   union all select 'broad_market', count(*) from public.universe_tickers('broad_market');
--
-- (จ) ความครบของข้อมูลวันล่าสุด  (is_complete = true)
--   select * from public.coverage_report(null);
--
-- (ฉ) พรุ่งนี้หลัง 08:20 น. — ประวัติสมาชิกบันทึกการปิด  (5 แถว field = is_active · true → false)
--   select snapshot_date, key, field, old_value, new_value from public.membership_changes
--   where field = 'is_active' order by snapshot_date desc limit 10;
