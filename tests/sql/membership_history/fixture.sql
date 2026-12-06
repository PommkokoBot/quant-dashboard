-- ฟิกซ์เจอร์: จำลองฐานข้อมูลจริงเฉพาะส่วนที่ไฟล์รอบนี้แตะ
do $$ begin
  if not exists (select 1 from pg_roles where rolname='anon') then create role anon; end if;
  if not exists (select 1 from pg_roles where rolname='authenticated') then create role authenticated; end if;
end $$;
create schema cron;
-- สตับ cron.schedule คืน jobid ปลอม และบันทึกว่าถูกเรียกด้วยอะไร
create table cron.job (jobid bigserial primary key, jobname text unique, schedule text, command text, active boolean default true);
create function cron.schedule(job_name text, schedule text, command text) returns bigint
language plpgsql as $$
declare v bigint;
begin
  insert into cron.job (jobname, schedule, command) values (job_name, schedule, command)
  on conflict (jobname) do update set schedule = excluded.schedule, command = excluded.command
  returning jobid into v;
  return v;
end $$;
insert into cron.job (jobname, schedule, command) values
 ('cleanup-expired-custom-drafts','0 19 * * *','SELECT public.cleanup_expired_drafts();'),
 ('daily-integrity-check','0 1 * * *','select public.run_integrity_check();'),
 ('daily-macro-revisions','10 1 * * *','select public.snapshot_macro_revisions();'),
 ('quarterly-classification','0 2 1-5 1,4,7,10 *','select public.compute_classification(current_date, ''live'')'),
 ('daily-facts-builder','0,30 4-8 * * *','select public.catch_up_daily_facts(10)');

create table public.instruments (
  id bigserial primary key,
  ticker text not null unique,
  name text not null,
  category text not null,
  theme text,
  market text not null default 'US',
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);
create table public.universe_def (
  universe text primary key, label_th text not null, base_category text, note text);
create table public.universe_member (
  universe text not null references public.universe_def(universe) on delete cascade,
  ticker text not null, sort_order int not null default 0, note text,
  primary key (universe, ticker));
create view public.instruments_active with (security_invoker = true) as
  select id, ticker, name, category, theme, market, created_at from public.instruments where is_active;
create or replace function public.universe_tickers(p_universe text)
returns table(instrument_id bigint, ticker text, sort_order integer)
language sql stable set search_path to 'public','pg_temp' as $$
  with d as (select * from public.universe_def where universe = p_universe)
  select i.id, i.ticker, coalesce(m.sort_order, 1000)::int
  from d join public.instruments_active i on i.category = d.base_category
  left join public.universe_member m on m.universe = d.universe and m.ticker = i.ticker
  union
  select i.id, i.ticker, m.sort_order
  from d join public.universe_member m on m.universe = d.universe
  join public.instruments_active i on i.ticker = m.ticker
  order by 3, 2;
$$;
insert into public.instruments (id,ticker,name,category,theme,market,is_active) values (1,'SPY','SPDR S&P 500 ETF Trust','broad_market','US Large Cap','US',true),(2,'QQQ','Invesco QQQ Trust (Nasdaq 100)','broad_market','US Large Cap Growth','US',true),(3,'DIA','SPDR Dow Jones Industrial Average ETF','broad_market','US Large Cap','US',true),(4,'IWM','iShares Russell 2000 ETF','broad_market','US Small Cap','US',true),(5,'ACWI','iShares MSCI ACWI ETF','broad_market','All-Country World','US',true),(6,'VT','Vanguard Total World Stock ETF','broad_market','Total World','US',true),(7,'EFA','iShares MSCI EAFE ETF','broad_market','Developed ex-US','US',true),(8,'EEM','iShares MSCI Emerging Markets ETF','broad_market','Emerging Markets','US',true),(9,'VGK','Vanguard FTSE Europe ETF','broad_market','Europe Regional','US',true),(10,'EWJ','iShares MSCI Japan ETF','broad_market','Japan','US',true),(11,'MCHI','iShares MSCI China ETF','broad_market','China','US',true),(12,'INDA','iShares MSCI India ETF','broad_market','India','US',true),(13,'EWY','iShares MSCI South Korea ETF','broad_market','South Korea','US',true),(14,'EWT','iShares MSCI Taiwan ETF','broad_market','Taiwan','US',true),(15,'EWU','iShares MSCI United Kingdom ETF','broad_market','United Kingdom','US',true),(16,'THD','iShares MSCI Thailand ETF','broad_market','Thailand (US-listed)','US',true),(17,'XLK','Technology Select Sector SPDR Fund','us_sector','Technology','US',true),(18,'XLF','Financial Select Sector SPDR Fund','us_sector','Financials','US',true),(19,'XLE','Energy Select Sector SPDR Fund','us_sector','Energy','US',true),(20,'XLV','Health Care Select Sector SPDR Fund','us_sector','Health Care','US',true),(21,'XLY','Consumer Discretionary Select Sector SPDR Fund','us_sector','Consumer Discretionary','US',true),(22,'XLP','Consumer Staples Select Sector SPDR Fund','us_sector','Consumer Staples','US',true),(23,'XLI','Industrial Select Sector SPDR Fund','us_sector','Industrials','US',true),(24,'XLB','Materials Select Sector SPDR Fund','us_sector','Materials','US',true),(25,'XLU','Utilities Select Sector SPDR Fund','us_sector','Utilities','US',true),(26,'XLRE','Real Estate Select Sector SPDR Fund','us_sector','Real Estate','US',true),(27,'XLC','Communication Services Select Sector SPDR Fund','us_sector','Communication Services','US',true),(28,'BOTZ','Global X Robotics & Artificial Intelligence ETF','thematic','AI & Robotics','US',true),(29,'ROBO','ROBO Global Robotics & Automation Index ETF','thematic','AI & Robotics','US',true),(30,'ARTY','iShares Future AI & Tech ETF','thematic','AI & Robotics','US',true),(31,'AIQ','Global X Artificial Intelligence & Technology ETF','thematic','AI & Robotics','US',true),(32,'THNQ','ROBO Global Artificial Intelligence ETF','thematic','AI & Robotics','US',true),(33,'CHAT','Roundhill Generative AI & Technology ETF','thematic','AI & Robotics','US',true),(34,'SMH','VanEck Semiconductor ETF','thematic','Semiconductor','US',true),(35,'SOXX','iShares Semiconductor ETF','thematic','Semiconductor','US',true),(36,'QTUM','Defiance Quantum ETF','thematic','Quantum Computing','US',true),(37,'CIBR','First Trust NASDAQ Cybersecurity ETF','thematic','Cybersecurity','US',true),(38,'HACK','ETFMG Prime Cyber Security ETF','thematic','Cybersecurity','US',true),(39,'SKYY','First Trust Cloud Computing ETF','thematic','Cloud Computing','US',true),(40,'WCLD','WisdomTree Cloud Computing Fund','thematic','Cloud Computing','US',true),(41,'ARKK','ARK Innovation ETF','thematic','Innovation/Disruptive','US',true),(42,'ARKG','ARK Genomic Revolution ETF','thematic','Genomics/Biotech/Health Innovation','US',true),(43,'IBB','iShares Biotechnology ETF','thematic','Genomics/Biotech/Health Innovation','US',true),(44,'HRTS','Tema GLP-1, Obesity & Cardiometabolic ETF','thematic','Genomics/Biotech/Health Innovation','US',true),(45,'ICLN','iShares Global Clean Energy ETF','thematic','Clean Energy','US',true),(46,'PBD','Invesco Global Clean Energy ETF','thematic','Clean Energy','US',true),(47,'URA','Global X Uranium ETF','thematic','Uranium/Nuclear','US',true),(48,'NLR','VanEck Uranium+Nuclear Energy ETF','thematic','Uranium/Nuclear','US',true),(49,'LIT','Global X Lithium & Battery Tech ETF','thematic','Battery/EV/Lithium','US',true),(50,'BATT','Amplify Lithium & Battery Technology ETF','thematic','Battery/EV/Lithium','US',true),(51,'ARKQ','ARK Autonomous Technology & Robotics ETF','thematic','Autonomous Vehicle & Robotics','US',true),(52,'DRIV','Global X Autonomous & Electric Vehicles ETF','thematic','Autonomous Vehicle & Robotics','US',true),(53,'ARKX','ARK Space Exploration & Innovation ETF','thematic','Space','US',true),(54,'UFO','Procure Space ETF','thematic','Space','US',true),(55,'ITA','iShares U.S. Aerospace & Defense ETF','thematic','Defense/Aerospace','US',true),(56,'XAR','SPDR S&P Aerospace & Defense ETF','thematic','Defense/Aerospace','US',true),(57,'KWEB','KraneShares CSI China Internet ETF','thematic','China Internet/Tech','US',true),(58,'BLOK','Amplify Transformational Data Sharing ETF','thematic','Blockchain/Crypto','US',true),(59,'IBIT','iShares Bitcoin Trust','thematic','Blockchain/Crypto','US',true),(60,'ETHA','iShares Ethereum Trust','thematic','Blockchain/Crypto','US',true),(61,'PHO','Invesco Water Resources ETF','thematic','Water','US',true),(62,'FIW','First Trust Water ETF','thematic','Water','US',true),(63,'PAVE','Global X U.S. Infrastructure Development ETF','thematic','Infrastructure (US + Global)','US',true),(64,'IGF','iShares Global Infrastructure ETF','thematic','Infrastructure (US + Global)','US',true),(65,'SRVR','Pacer Data & Infrastructure Real Estate ETF','thematic','Digital Infrastructure/Data Center REIT','US',true),(66,'GRID','First Trust NASDAQ Clean Edge Smart Grid Infrastructure ETF','thematic','Smart Grid Infrastructure','US',true),(67,'ESPO','VanEck Video Gaming and eSports ETF','thematic','Gaming/Esports','US',true),(68,'FINX','Global X FinTech ETF','thematic','Fintech','US',true),(69,'METV','Roundhill Ball Metaverse ETF','thematic','Metaverse/VR','US',true),(70,'REMX','VanEck Rare Earth/Strategic Metals ETF','thematic','Rare Earth/Critical Minerals','US',true),(71,'UFOX','Defiance Space and Connective Tech ETF','thematic','5G','US',true),(72,'MOO','VanEck Agribusiness ETF','thematic','Agriculture/Agtech/Food Innovation','US',true),(73,'KROP','Global X AgTech & Food Innovation ETF','thematic','Agriculture/Agtech/Food Innovation','US',true),(74,'EBIZ','Global X E-commerce ETF','thematic','E-Commerce','US',true),(75,'SNSR','Global X Internet of Things ETF','thematic','Internet of Things (IoT)','US',true),(76,'SOCL','Global X Social Media ETF','thematic','Social Media','US',true),(77,'PAWZ','ProShares Pet Care ETF','thematic','Pet Care','US',true),(78,'AGNG','Global X Aging Population ETF','thematic','Aging Population','US',true),(80,'CRBN','iShares MSCI ACWI Low Carbon Target ETF','thematic','Carbon Transition/Low Carbon','US',true),(81,'PRNT','The 3D Printing ETF','thematic','3D Printing/Advanced Manufacturing','US',true),(83,'VEGN','US Vegan Climate ETF','thematic','Vegan/Sustainable Consumption','US',true),(84,'DBC','Invesco DB Commodity Index Tracking Fund','commodity','Broad Commodity Index','US',true),(85,'GSG','iShares S&P GSCI Commodity-Indexed Trust','commodity','Broad Commodity Index','US',true),(86,'GLD','SPDR Gold Shares','commodity','Gold','US',true),(87,'IAU','iShares Gold Trust','commodity','Gold','US',false),(88,'SLV','iShares Silver Trust','commodity','Silver','US',true),(89,'USO','United States Oil Fund','commodity','Oil','US',true),(90,'BNO','United States Brent Oil Fund','commodity','Oil','US',true),(91,'UNG','United States Natural Gas Fund','commodity','Natural Gas','US',true),(92,'DBB','Invesco DB Base Metals Fund','commodity','Base Metals/Copper','US',true),(93,'CPER','United States Copper Index Fund','commodity','Base Metals/Copper','US',true),(94,'DBA','Invesco DB Agriculture Fund','commodity','Agriculture','US',true),(100,'IEF','iShares 7-10 Year Treasury Bond ETF','bond','US Government Bond','US',true),(101,'VNQ','Vanguard Real Estate ETF','reit','US REIT','US',true);
insert into public.universe_def (universe,label_th,base_category,note) values
('asset_class','ประเภทสินทรัพย์',null,'รายชื่อตายตัว 6 ตัว'),
('broad_market','ตลาดกว้าง','broad_market','หมวด broad_market ทั้งหมด บวก IEF และ VNQ');
insert into public.universe_member (universe,ticker,sort_order,note) values
('asset_class','SPY',1,'หุ้นสหรัฐ'),('asset_class','EFA',2,'ตลาดพัฒนาแล้วนอกสหรัฐ'),
('asset_class','EEM',3,'ตลาดเกิดใหม่'),('asset_class','IEF',4,'พันธบัตรสหรัฐ 7-10 ปี'),
('asset_class','VNQ',5,'อสังหาริมทรัพย์สหรัฐ'),('asset_class','DBC',6,'สินค้าโภคภัณฑ์'),
('broad_market','IEF',1,'ส่วนเพิ่มนอกหมวด broad_market'),
('broad_market','VNQ',2,'ส่วนเพิ่มนอกหมวด broad_market');
select setval('public.instruments_id_seq', (select max(id) from public.instruments));
