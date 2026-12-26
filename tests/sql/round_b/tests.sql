-- ชุด round_b · ทุกข้อฟ้องด้วย raise exception
create function pg_temp.ok(p_cond boolean, p_msg text) returns void language plpgsql as $$
begin if p_cond is distinct from true then raise exception '❌ %', p_msg; end if; end $$;

-- T1 ทะเบียน
select pg_temp.ok((select count(*) from public.instruments_active)=22, 'T1 ต้องเปิดใช้ 7 เดิม + 15 ใหม่');
select pg_temp.ok((select jsonb_object_agg(category,n) from (select category,count(*) n from public.instruments_active group by 1) x)
  = '{"bond":6,"reit":1,"currency":2,"thematic":3,"commodity":1,"broad_market":9}'::jsonb, 'T1 จำนวนแต่ละหมวด');
select pg_temp.ok(not exists (select 1 from public.instruments where ticker in ('EIDO','VNM','EWS','EWM')), 'T1 เพื่อนบ้านไทยต้องไม่ถูกเพิ่ม');
select pg_temp.ok((select is_active from public.instruments where ticker='OFF')=false, 'T1 กองที่ปิดไว้ต้องยังปิด');
do $$ begin
  begin insert into public.instruments(ticker,name,category) values ('ZZZ','z','currencyy'); 
  exception when check_violation then return; end;
  raise exception '❌ T1 หมวดที่สะกดผิดต้องถูกปฏิเสธ';
end $$;

-- T2 universe
select pg_temp.ok((select array_agg(ticker order by sort_order,ticker) from public.universe_tickers('bond_fx'))
  = array['HYG','IEF','LQD','SHY','TIP','TLT','UUP','FXY'], 'T2 bond_fx');
select pg_temp.ok((select array_agg(ticker order by sort_order) from public.universe_tickers('asset_class'))
  = array['SPY','EFA','EEM','IEF','VNQ','DBC'], 'T2 asset_class ต้องไม่ขยับ');
select pg_temp.ok((select count(*) from public.universe_tickers('broad_market'))=11
  and not exists (select 1 from public.universe_tickers('broad_market') where ticker in ('TLT','UUP','GDX')), 'T2 broad_market');

-- T3 Breadth: ราคาของกองใหม่เข้าแล้ว พันธบัตรและค่าเงินขึ้นหมด กองอื่นลงหมด
select legacy.fill(ticker, category in ('bond','currency')) from public.instruments
 where id not in (select instrument_id from public.ohlcv_daily);
select pg_temp.ok((select (universe,above_sma200)=(14,0) from public.breadth_series(30) order by date desc limit 1), 'T3 ต้องนับ 14 กอง ไม่มีพันธบัตรและค่าเงิน');
select pg_temp.ok((select (universe,above_sma200)=(22,8) from legacy.breadth_series(30) order by date desc limit 1), 'T3 สูตรเดิมต้องนับ 22/8 (ไม่งั้นข้อบนไม่ได้พิสูจน์อะไร)');
-- กองที่นับทั้งสองสูตรต้องได้ค่าเท่ากันทุกวัน
update public.instruments set is_active=false where category in ('bond','currency');
select pg_temp.ok(not exists (select * from public.breadth_series(200) except select * from legacy.breadth_series(200))
  and (select count(*) from public.breadth_series(200))=(select count(*) from legacy.breadth_series(200)), 'T3 กองอื่นต้องได้ค่าเท่าสูตรเดิม');
update public.instruments set is_active=true where category in ('bond','currency');

-- T4 facts_drift: จำลองวันขึ้น XD · แผ่นตรึงผลตอบแทนจากราคา แล้ว Yahoo มาปรับ adj ทีหลัง
create temp table d as select max(date) as td, max(date) filter (where date < (select max(date) from public.ohlcv_daily)) as pd from public.ohlcv_daily;
insert into public.daily_facts select td, jsonb_build_object('groups',jsonb_build_object('ret.day',jsonb_build_object('values',
  (select jsonb_object_agg(i.ticker, jsonb_build_array((n.close/p.close-1)*100)) from public.instruments_active i
    join public.ohlcv_daily n on n.instrument_id=i.id and n.date=d.td join public.ohlcv_daily p on p.instrument_id=i.id and p.date=d.pd)))) from d;
select pg_temp.ok((select (n_compared,n_drift)=(22,0) from public.facts_drift(5,0.05)), 'T4 ยังไม่มีอะไรเปลี่ยน ต้องเป็น 0');
update public.ohlcv_daily o set adj_close=close*0.9967 from public.instruments i, d where i.id=o.instrument_id and i.category='bond' and o.date<d.td;
select pg_temp.ok((select n_drift=0 from public.facts_drift(5,0.05)), 'T4 ปันผลพันธบัตร 6 กองต้องไม่นับ');
select pg_temp.ok((select n_drift=6 from legacy.facts_drift(5,0.05)), 'T4 สูตรเดิมต้องดัง 6 กอง (ไม่งั้นข้อบนไม่ได้พิสูจน์อะไร)');
-- หุ้นและค่าเงินที่ปันผลมาช้ายังต้องถูกนับ (แบบ EWT 15 ธ.ค. 2026)
update public.ohlcv_daily o set adj_close=close*0.91 from public.instruments i, d where i.id=o.instrument_id and i.ticker in ('EEM','UUP') and o.date<d.td;
select pg_temp.ok((select n_drift=2 and worst_ticker in ('EEM','UUP') from public.facts_drift(5,0.05)), 'T4 หมวดอื่นต้องยังถูกนับ');
-- พันธบัตรที่ราคาผิดจริง (ไม่ตรงทั้งสองแบบ) ต้องถูกนับ และรายงานค่าที่ใกล้กว่า
update public.daily_facts set facts=jsonb_set(facts,'{groups,ret.day,values,TLT}','[-30.0]');
select pg_temp.ok((select n_drift=3 and worst_ticker='TLT' and worst_frozen=-30 and max_diff_pp between 30 and 30.2 from public.facts_drift(5,0.05)), 'T4 พันธบัตรที่ราคาผิดจริงต้องถูกจับ');

-- T5 สิทธิ์และ search_path ไม่หาย
select pg_temp.ok(has_function_privilege('authenticated','public.breadth_series(integer)','execute'), 'T5 หน้าเว็บต้องเรียก breadth_series ได้');
select pg_temp.ok((select bool_and('search_path=public, pg_temp'=any(proconfig)) from pg_proc where oid in ('public.breadth_series(integer)'::regprocedure,'public.facts_drift(integer,double precision)'::regprocedure)), 'T5 search_path');
select 'ผ่านครบ 5 กลุ่ม' as result;
