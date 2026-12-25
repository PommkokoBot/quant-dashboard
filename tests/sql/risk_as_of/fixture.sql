-- ฟิกซ์เจอร์ของชุด risk_as_of
-- ฟังก์ชันทุกตัวด้านล่างอ่านจาก prod ผ่าน pg_get_functiondef เมื่อ 25 ธ.ค. 2026 (หลัง N1)
-- build_daily_facts จึงรันจนจบจริง ไม่ใช่สตับ · ราคาเป็นของสังเคราะห์
-- วันที่อิงวันนี้โดยตั้งใจ เพราะ risk_metrics และ breadth_series บน prod อิง current_date ·
-- เทสต์ไม่ตรึงค่าตัวเลข แต่เทียบกับสูตรเดิม จึงไม่เคลื่อนตามนาฬิกา
do $$ begin
  if not exists (select 1 from pg_roles where rolname='anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname='authenticated') then create role authenticated nologin; end if;
  if not exists (select 1 from pg_roles where rolname='service_role') then create role service_role nologin bypassrls; end if;
end $$;
create schema legacy; create schema auth;
create function auth.uid() returns uuid language sql stable as 'select null::uuid';
create function public.get_masked_email(uuid) returns text language sql stable as 'select null::text';
create table public.instruments (id bigserial primary key, ticker text unique not null, name text not null, category text not null, theme text, market text not null default 'US', is_active boolean not null default true, created_at timestamptz not null default now());
create view public.instruments_active with (security_invoker=true) as select id,ticker,name,category,theme,market,created_at from public.instruments where is_active;
create table public.ohlcv_daily (instrument_id bigint not null references public.instruments(id) on delete cascade, date date not null, open numeric, high numeric, low numeric, close numeric, adj_close numeric, volume bigint, created_at timestamptz not null default now(), fetched_at timestamptz, primary key(instrument_id,date));
create view public.ohlcv_adj with (security_invoker=true) as select instrument_id,date,open*(adj_close/close) adj_open,high*(adj_close/close) adj_high,low*(adj_close/close) adj_low,adj_close,volume,close raw_close,adj_close/close adj_factor from public.ohlcv_daily o where close>0;
create table public.daily_facts (trade_date date primary key, facts jsonb not null, facts_version text not null default 'v1', generated_at timestamptz not null default now());
create table public.macro_series (series_id text, date date, value numeric, source text, created_at timestamptz default now(), primary key(series_id,date));
create table public.integrity_log (id bigserial primary key, run_at timestamptz default now(), check_name text, status text, bad_rows bigint, detail text);
create table public.fetch_log (id bigserial primary key, run_at timestamptz default now(), instrument_id bigint, status text, message text, detail jsonb);
create table public.event_types (code text primary key, name_th text, name_en text, category text, source text, nontrading_shift text, show_default bool, sort_order int, source_note text, updated_at timestamptz);
create table public.event_groups (id bigserial primary key, name text, color text, kind text, user_id uuid, status text, expires_at timestamptz, created_at timestamptz, updated_at timestamptz);
create table public.market_events (id bigserial primary key, event_type text, event_date date, note text, source text, created_at timestamptz, updated_at timestamptz, user_id uuid, status text, expires_at timestamptz, color text, name text, group_id bigint, end_date date);
create table public.universe_def (universe text primary key, label_th text, base_category text, note text);
create table public.universe_member (universe text, ticker text, sort_order int, note text, primary key(universe,ticker));
create table public.fact_pair (code text primary key, label_th text, left_kind text, left_ref text, right_kind text, right_ref text, days int, enabled bool, sort_order int, note text);
create table public.instrument_classification (as_of_quarter date, instrument_id bigint, ticker text, bucket text, primary key(as_of_quarter,instrument_id));

insert into public.instruments(ticker,name,category,is_active) values ('SPY','SPY','broad_market',true),('AAA','AAA','thematic',true),('BBB','BBB','thematic',true),('CCC','CCC','us_sector',true),('NEW','NEW','thematic',true),('OFF','OFF','thematic',false);
-- ราคาแกว่งไม่ซ้ำกันทุกกอง และ adj ≠ close · NEW มีแค่ 10 บาร์ (ATR 14 ต้องเป็น null)
insert into public.ohlcv_daily(instrument_id,date,open,high,low,close,adj_close,volume,fetched_at)
select i.id, d, c, c*(1+0.004*(1+abs(sin(n*0.7+i.id)))), c*(1-0.005*(1+abs(cos(n*0.9+i.id)))), c, c*0.97, 1000+(n*37+i.id*11)%500, (d+2)::timestamptz
from public.instruments i,
 lateral (select g::date d, (row_number() over (order by g))::int n from generate_series(current_date-1100, current_date-1, interval '1 day') g where extract(isodow from g)<6) x,
 lateral (select round((100+0.03*n+9*sin(n/23.0+i.id)+3*sin(n/5.0*i.id))::numeric,4) c) p
where i.ticker<>'NEW' or d > current_date-15;
insert into public.universe_def values ('asset_class','x',null,null),('broad_market','x','broad_market',null);
insert into public.universe_member values ('asset_class','SPY',1,null);
insert into public.fact_pair values ('aaa_spy','AAA − SPY','ticker','AAA','ticker','SPY',21,true,1,null);
insert into public.instrument_classification select date_trunc('quarter',current_date)::date,id,ticker,'market_beta' from public.instruments;
insert into public.macro_series(series_id,date,value) select 'DGS10',g::date,4 from generate_series(current_date-60,current_date-1,interval '1 day') g;
grant usage on schema public to anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.period_end_closes(p_instrument_ids bigint[], p_granularity text, p_start_date date DEFAULT NULL::date, p_end_date date DEFAULT NULL::date, p_complete_only boolean DEFAULT false)
 RETURNS TABLE(instrument_id bigint, period_end date, adj_close numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
with cutoff as (
  select case
           when not p_complete_only or p_granularity = 'day' then null
           else date_trunc(p_granularity, (select max(date) from public.ohlcv_daily))::date
         end as c
),
filtered as (
  select
    o.instrument_id,
    o.date,
    o.adj_close,
    case when p_granularity = 'month' then date_trunc('month', o.date)::date
         when p_granularity = 'week'  then date_trunc('week', o.date)::date
         when p_granularity = 'day'   then o.date
    end as period_start
  from public.ohlcv_daily o
  where o.instrument_id = any(p_instrument_ids)
    and o.adj_close is not null
    and p_granularity in ('day', 'week', 'month')
    and (p_start_date is null or o.date >= p_start_date)
    and (p_end_date is null or o.date <= p_end_date)
)
select distinct on (f.instrument_id, f.period_start)
  f.instrument_id,
  f.date as period_end,
  f.adj_close
from filtered f, cutoff
where cutoff.c is null or f.period_start < cutoff.c
order by f.instrument_id, f.period_start, f.date desc;
$function$;

CREATE OR REPLACE FUNCTION public.period_volume_series(p_instrument_ids bigint[], p_granularity text, p_start_date date DEFAULT NULL::date, p_end_date date DEFAULT NULL::date, p_complete_only boolean DEFAULT false)
 RETURNS TABLE(instrument_id bigint, period_end date, volume numeric, adj_close numeric, adj_open numeric, adj_high numeric, adj_low numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
with cutoff as (
  select case
           when not p_complete_only or p_granularity = 'day' then null
           else date_trunc(p_granularity, (select max(date) from public.ohlcv_daily))::date
         end as c
),
filtered as (
  select
    o.instrument_id,
    o.date,
    o.adj_close,
    o.volume,
    case when o.close is not null and o.close > 0 and o.adj_close is not null
         then o.adj_close / o.close else 1 end as f,
    o.open, o.high, o.low,
    case when p_granularity = 'month' then date_trunc('month', o.date)::date
         when p_granularity = 'week'  then date_trunc('week',  o.date)::date
         when p_granularity = 'day'   then o.date
    end as period_start
  from public.ohlcv_daily o, cutoff
  where o.instrument_id = any(p_instrument_ids)
    and o.volume is not null
    and p_granularity in ('day', 'week', 'month')
    and (p_start_date is null or o.date >= p_start_date)
    and (p_end_date is null or o.date <= p_end_date)
    and (cutoff.c is null
         or (case when p_granularity = 'month' then date_trunc('month', o.date)::date
                  else date_trunc('week', o.date)::date end) < cutoff.c)
),
agg as (
  select
    f.instrument_id,
    max(f.date) as period_end,
    sum(f.volume)::numeric as volume,
    (max(array[(f.date - date '1900-01-01')::numeric, f.adj_close]))[2] as adj_close,
    (min(array[(f.date - date '1900-01-01')::numeric, f.open * f.f]))[2] as adj_open,
    max(f.high * f.f) as adj_high,
    min(f.low * f.f) as adj_low
  from filtered f
  group by f.instrument_id, f.period_start
)
select a.instrument_id, a.period_end, a.volume, a.adj_close, a.adj_open, a.adj_high, a.adj_low
from agg a
order by a.instrument_id, a.period_end;
$function$;

CREATE OR REPLACE FUNCTION public.trailing_returns(p_instrument_ids bigint[], p_granularity text, p_lookbacks integer[], p_complete_only boolean DEFAULT false, p_start_date date DEFAULT NULL::date, p_as_of date DEFAULT NULL::date)
 RETURNS TABLE(instrument_id bigint, lookback integer, period_end date, return_pct double precision)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with lk as (select distinct unnest(p_lookbacks) as lb),
  anchor as (select coalesce(p_as_of, (select max(o.date) from public.ohlcv_daily o)) as a),
  bound as (
    select coalesce(p_start_date,
      (select a from anchor) -
      (case p_granularity
         when 'day'   then ((select max(lb) from lk) + 2) * 22 / 10 + 40
         when 'week'  then ((select max(lb) from lk) + 2) * 8      + 40
         when 'month' then ((select max(lb) from lk) + 2) * 32     + 90
       end)::int) as d),
  s as materialized (
    select c.instrument_id as iid, c.period_end, c.adj_close::float8 as close,
           row_number() over (partition by c.instrument_id order by c.period_end desc) as rn
    from bound, anchor, public.period_end_closes(p_instrument_ids, p_granularity, bound.d, anchor.a, p_complete_only) c),
  last_row as materialized (select iid, period_end, close from s where rn = 1)
  select l.iid, lk.lb, l.period_end,
         case when b.close is not null and b.close <> 0 then (l.close / b.close - 1) * 100 end
  from last_row l
  cross join lk
  left join s b on b.iid = l.iid and b.rn = lk.lb + 1
$function$;

CREATE OR REPLACE FUNCTION public.volume_anomaly(p_instrument_ids bigint[], p_granularity text, p_baseline integer, p_complete_only boolean DEFAULT false, p_start_date date DEFAULT NULL::date, p_as_of date DEFAULT NULL::date)
 RETURNS TABLE(instrument_id bigint, period_end date, volume double precision, geo_mean double precision, sd_log double precision, z_score double precision, rvol double precision)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with anchor as (select coalesce(p_as_of, (select max(o.date) from public.ohlcv_daily o)) as a),
  bound as (
    select coalesce(p_start_date,
      (select a from anchor) -
      (case p_granularity
         when 'day'   then (p_baseline + 3) * 22 / 10 + 40
         when 'week'  then (p_baseline + 3) * 8      + 40
         when 'month' then (p_baseline + 3) * 32     + 90
       end)::int) as d),
  v as materialized (
    select c.instrument_id as iid, c.period_end, c.volume::float8 as vol,
           case when c.volume is not null and c.volume > 0 then ln(c.volume::float8) end as lg,
           row_number() over (partition by c.instrument_id order by c.period_end desc) as rn
    from bound, anchor, public.period_volume_series(p_instrument_ids, p_granularity, bound.d, anchor.a, p_complete_only) c),
  cur as materialized (select iid, period_end, vol, lg from v where rn = 1),
  base as materialized (
    select iid, count(*)::int as n, count(lg)::int as n_ok,
           avg(lg) as mean_log, stddev_samp(lg) as sd_log
    from v where rn between 2 and p_baseline + 1
    group by iid)
  select c.iid, c.period_end, c.vol, g.geo, b.sd_log,
         case when c.lg is not null and g.geo is not null
                   and b.sd_log is not null and b.sd_log > 0
              then (c.lg - b.mean_log) / b.sd_log end,
         case when g.geo is not null and g.geo > 0 then c.vol / g.geo end
  from cur c
  left join base b on b.iid = c.iid and b.n = p_baseline and b.n_ok = p_baseline
  cross join lateral (select case when b.mean_log is not null then exp(b.mean_log) end as geo) g
$function$;

CREATE OR REPLACE FUNCTION public.risk_metrics(p_instrument_ids bigint[] DEFAULT NULL::bigint[])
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
      and v.date >= current_date - interval '18 months'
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

CREATE OR REPLACE FUNCTION public.breadth_series(p_days integer DEFAULT 504)
 RETURNS TABLE(date date, universe integer, new_hi integer, new_lo integer, above_sma200 integer, pct_above_sma200 double precision)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with base as materialized (
    select v.instrument_id, v.date,
           v.adj_high::float8 h, v.adj_low::float8 l, v.adj_close::float8 c
    from public.ohlcv_adj v
    join public.instruments i on i.id = v.instrument_id
    where i.is_active
      and v.date >= current_date - make_interval(days => (p_days + 400))
  ), w as materialized (
    select instrument_id, date, c,
           max(h) over (partition by instrument_id order by date rows between 251 preceding and 1 preceding) hi_prev,
           min(l) over (partition by instrument_id order by date rows between 251 preceding and 1 preceding) lo_prev,
           avg(c) over (partition by instrument_id order by date rows between 199 preceding and current row) sma200,
           count(*) over (partition by instrument_id order by date rows between 251 preceding and current row) n,
           h, l
    from base
  )
  select w.date,
         count(*) filter (where w.n = 252)::int,
         count(*) filter (where w.n = 252 and w.h > w.hi_prev)::int,
         count(*) filter (where w.n = 252 and w.l < w.lo_prev)::int,
         count(*) filter (where w.n = 252 and w.c > w.sma200)::int,
         100.0 * count(*) filter (where w.n = 252 and w.c > w.sma200)
               / nullif(count(*) filter (where w.n = 252), 0)
  from w
  where w.date >= current_date - make_interval(days => p_days)
  group by w.date
  order by w.date;
$function$;

CREATE OR REPLACE FUNCTION public.pair_spreads(p_as_of date)
 RETURNS TABLE(code text, label_th text, spread_pct double precision, pctile double precision, n_days integer, window_start date, note text)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with px as materialized (
    select o.instrument_id as iid, o.date as d, o.adj_close::float8 as c
    from public.ohlcv_daily o
    join public.instruments_active i on i.id = o.instrument_id
    where o.date >= p_as_of - 1300 and o.date <= p_as_of),
  r as materialized (
    select iid, d,
           c / nullif(lag(c, (select max(days) from public.fact_pair)) over (partition by iid order by d), 0) - 1 as rr
    from px),
  tick as (
    select fp.code, r.d, i.ticker, r.rr
    from public.fact_pair fp
    join public.instruments_active i on i.ticker in (fp.left_ref, fp.right_ref)
    join r on r.iid = i.id
    where fp.enabled and fp.left_kind = 'ticker'),
  tick_sp as (
    select fp.code, t.d,
           (max(t.rr) filter (where t.ticker = fp.left_ref) -
            max(t.rr) filter (where t.ticker = fp.right_ref)) * 100 as spread
    from tick t join public.fact_pair fp on fp.code = t.code
    group by fp.code, t.d),
  bkt as (
    select fp.code, r.d, m.bucket, avg(r.rr) as gr
    from public.fact_pair fp
    join public.instrument_classification m on m.bucket in (fp.left_ref, fp.right_ref)
    join r on r.iid = m.instrument_id and m.as_of_quarter = date_trunc('quarter', r.d)::date
    where fp.enabled and fp.left_kind = 'bucket' and r.rr is not null
    group by fp.code, r.d, m.bucket),
  bkt_sp as (
    select fp.code, b.d,
           (max(b.gr) filter (where b.bucket = fp.left_ref) -
            max(b.gr) filter (where b.bucket = fp.right_ref)) * 100 as spread
    from bkt b join public.fact_pair fp on fp.code = b.code
    group by fp.code, b.d),
  clean as (
    select code, d, spread
    from (select * from tick_sp union all select * from bkt_sp) z
    where spread is not null),
  last_sp as (select distinct on (code) code, d, spread from clean order by code, d desc)
  select l.code, fp.label_th, l.spread,
         100.0 * (select count(*) from clean x where x.code = l.code and x.spread <= l.spread)
               / nullif((select count(*) from clean x where x.code = l.code), 0),
         (select count(*)::int from clean x where x.code = l.code),
         (select min(d) from clean x where x.code = l.code),
         fp.note
  from last_sp l join public.fact_pair fp on fp.code = l.code
$function$;

CREATE OR REPLACE FUNCTION public.seasonal_stats(p_instrument_id bigint, p_period_type text, p_period integer, p_lookback_years integer DEFAULT NULL::integer, p_end_year integer DEFAULT NULL::integer, p_complete_only boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
with cutoff as (
  select case
           when not p_complete_only then null
           else date_trunc(p_period_type, (select max(date) from public.ohlcv_daily))::date
         end as c
),
period_agg as (
  select
    case when p_period_type = 'month' then date_trunc('month', date)::date
         when p_period_type = 'week' then date_trunc('week', date)::date
    end as period_start,
    date,
    adj_close
  from public.ohlcv_daily
  where instrument_id = p_instrument_id
    and adj_close is not null
),
period_last as (
  select distinct on (pa.period_start)
    pa.period_start, pa.adj_close
  from period_agg pa, cutoff
  where cutoff.c is null or pa.period_start < cutoff.c
  order by pa.period_start, pa.date desc
),
with_ret as (
  select
    period_start,
    adj_close / nullif(lag(adj_close) over (order by period_start), 0) - 1 as ret,
    case when p_period_type = 'month' then extract(month from period_start)::int
         when p_period_type = 'week' then extract(week from period_start)::int
    end as period_num,
    case when p_period_type = 'week' then extract(isoyear from period_start)::int
         else extract(year from period_start)::int
    end as yr
  from period_last
),
filtered as (
  select * from with_ret
  where period_num = p_period and ret is not null
    and (p_end_year is null or yr <= p_end_year)
),
lookback as (
  select * from filtered
  order by yr desc
  limit case when p_lookback_years is null then null else p_lookback_years end
),
stats as (
  select
    count(*) as n,
    avg(ret) as mean,
    percentile_cont(0.5) within group (order by ret) as median,
    exp(avg(ln(1+ret))) - 1 as geo_mean,
    stddev_samp(ret) as sd,
    avg(case when ret > 0 then ret end) as avg_win,
    max(ret) as best_obs,
    min(ret) as worst_obs,
    avg(case when ret < 0 then ret end) as avg_loss,
    100.0 * avg(case when ret > 0 then 1 else 0 end) as win_freq,
    100.0 * avg(case when ret < 0 then 1 else 0 end) as loss_freq,
    sqrt(avg(power(least(ret,0),2))) as downside_dev,
    sum(case when ret>0 then ret else 0 end) as sum_pos,
    sum(case when ret<0 then ret else 0 end) as sum_neg
  from lookback
),
extra as (
  select
    100.0 * avg(case when l.ret > s.mean then 1 else 0 end) as above_mean_freq,
    100.0 * avg(case when l.ret < s.mean then 1 else 0 end) as below_mean_freq,
    100.0 * avg(case when l.ret > s.mean + 2*s.sd then 1 else 0 end) as tail_win_freq,
    100.0 * avg(case when l.ret < s.mean - 2*s.sd then 1 else 0 end) as tail_loss_freq
  from lookback l cross join stats s
),
tail_n as (
  select greatest(1, round(0.05 * (select n from stats))::int) as n_tail
),
cvar as (
  select avg(t.ret) as cvar5, (select n_tail from tail_n) as n_tail
  from (
    select ret from lookback order by ret asc limit (select n_tail from tail_n)
  ) t
)
select jsonb_build_object(
  'n', s.n,
  'mean_pct', round((s.mean*100)::numeric, 4),
  'median_pct', round((s.median*100)::numeric, 4),
  'geometric_mean_pct', round((s.geo_mean*100)::numeric, 4),
  'win_frequency_pct', round(s.win_freq::numeric, 2),
  'average_win_pct', round((s.avg_win*100)::numeric, 4),
  'best_observation_pct', round((s.best_obs*100)::numeric, 4),
  'above_mean_frequency_pct', round(e.above_mean_freq::numeric, 2),
  'tail_win_frequency_pct', round(e.tail_win_freq::numeric, 2),
  'loss_frequency_pct', round(s.loss_freq::numeric, 2),
  'average_loss_pct', round((s.avg_loss*100)::numeric, 4),
  'worst_observation_pct', round((s.worst_obs*100)::numeric, 4),
  'below_mean_frequency_pct', round(e.below_mean_freq::numeric, 2),
  'tail_loss_frequency_pct', round(e.tail_loss_freq::numeric, 2),
  'standard_deviation_pct', round((s.sd*100)::numeric, 4),
  'downside_deviation_pct', round((s.downside_dev*100)::numeric, 4),
  'cvar_5pct_pct', round((c.cvar5*100)::numeric, 4),
  'cvar_5pct_n', c.n_tail,
  'risk_adjusted_return_x', round((s.mean/nullif(s.sd,0))::numeric, 4),
  'downside_adjusted_return_x', round((s.mean/nullif(s.downside_dev,0))::numeric, 4),
  'payoff_ratio_x', round((s.avg_win/nullif(abs(s.avg_loss),0))::numeric, 4),
  'gain_to_pain_ratio_x', round((s.sum_pos/nullif(abs(s.sum_neg),0))::numeric, 4)
)
from stats s cross join extra e cross join cvar c;
$function$;

CREATE OR REPLACE FUNCTION public.seasonal_baseline(p_instrument_id bigint, p_period_type text, p_lookback_years integer, p_end_year integer)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with period_last as (
    select distinct on (date_trunc(p_period_type, o.date)::date)
      date_trunc(p_period_type, o.date)::date as period_start,
      o.adj_close
    from public.ohlcv_daily o
    where o.instrument_id = p_instrument_id and o.adj_close is not null
    order by 1, o.date desc
  ),
  with_ret as (
    select period_start,
           adj_close / nullif(lag(adj_close) over (order by period_start), 0) - 1 as ret,
           case when p_period_type = 'week' then extract(isoyear from period_start)::int
                else extract(year from period_start)::int end as yr
    from period_last
  ),
  f as (
    select ret from with_ret
    where ret is not null
      and yr between p_end_year - p_lookback_years + 1 and p_end_year
  )
  select jsonb_build_object(
    'n',         count(*),
    'win_pct',   round((100.0 * avg(case when ret > 0 then 1 else 0 end))::numeric, 1),
    'mean_pct',  round((100.0 * avg(ret))::numeric, 3),
    'window',    (p_end_year - p_lookback_years + 1)::text || '-' || p_end_year::text,
    'note',      'ทุก' || case when p_period_type = 'week' then 'สัปดาห์' else 'เดือน' end ||
                 'ในช่วงเดียวกัน ไม่เจาะจงงวด — ใช้เป็นฐานเทียบของตัวเลขฤดูกาล')
  from f;
$function$;

CREATE OR REPLACE FUNCTION public.universe_tickers(p_universe text)
 RETURNS TABLE(instrument_id bigint, ticker text, sort_order integer)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with d as (select * from public.universe_def where universe = p_universe)
  select i.id, i.ticker, coalesce(m.sort_order, 1000)::int
  from d
  join public.instruments_active i
    on i.category = d.base_category
  left join public.universe_member m
    on m.universe = d.universe and m.ticker = i.ticker
  union
  select i.id, i.ticker, m.sort_order
  from d
  join public.universe_member m on m.universe = d.universe
  join public.instruments_active i on i.ticker = m.ticker
  order by 3, 2;
$function$;

CREATE OR REPLACE FUNCTION public.seasonal_block(p_trade_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  c_ticker     constant text := 'SPY';   -- ประกาศล่วงหน้า ห้ามเลือกตอนเขียน
  c_min_n      constant int  := 8;
  c_week_years constant int  := 10;
  c_mon_years  constant int  := 20;
  v_td    date;
  v_iid   bigint;
  v_mon_this  date;       -- วันจันทร์ของสัปดาห์ที่ข้อมูลอยู่
  v_mon_next  date;
  v_wk_cur    int;
  v_wk_next   int;
  v_end_year  int;
  v_new_month int;
  v_crossing  boolean;
  v_cur   jsonb; v_next jsonb; v_mon jsonb;
  v_bw    jsonb; v_bm   jsonb;
begin
  v_td := coalesce(p_trade_date, (select max(o.date) from public.ohlcv_daily o));
  select id into v_iid from public.instruments where ticker = c_ticker;
  if v_td is null or v_iid is null then
    return jsonb_build_object('source','seasonal_stats','available',false,
                              'reason','ไม่มีข้อมูลราคา หรือไม่พบกองที่ประกาศไว้');
  end if;

  v_mon_this := date_trunc('week', v_td)::date;
  v_mon_next := v_mon_this + 7;
  v_wk_cur   := extract(week from v_mon_this)::int;
  v_wk_next  := extract(week from v_mon_next)::int;
  -- ใช้เฉพาะปีที่จบแล้ว · ISO year เพราะ seasonal_stats ใช้ ISO year กับสัปดาห์
  v_end_year := extract(isoyear from v_mon_this)::int - 1;

  -- สัปดาห์ถัดไปคร่อมเข้าเดือนใหม่หรือยัง (ดูวันอาทิตย์ปลายสัปดาห์ถัดไป)
  v_crossing  := extract(month from (v_mon_next + 6)) <> extract(month from v_td);
  v_new_month := extract(month from (v_mon_next + 6))::int;

  v_cur  := public.seasonal_stats(v_iid, 'week', v_wk_cur,  c_week_years, v_end_year, false);
  v_next := public.seasonal_stats(v_iid, 'week', v_wk_next, c_week_years, v_end_year, false);
  v_bw   := public.seasonal_baseline(v_iid, 'week',  c_week_years, v_end_year);

  if v_crossing then
    v_mon := public.seasonal_stats(v_iid, 'month', v_new_month, c_mon_years,
                                   extract(year from v_mon_this)::int - 1, false);
    v_bm  := public.seasonal_baseline(v_iid, 'month', c_mon_years,
                                      extract(year from v_mon_this)::int - 1);
  end if;

  return jsonb_build_object(
    'source', format('seasonal_stats(%s, ปีที่จบแล้วถึง %s) + seasonal_baseline', c_ticker, v_end_year),
    'instrument', c_ticker,
    'unit', 'pct',
    'min_n', c_min_n,
    'note', 'ตัวเลขฤดูกาลทุกตัวในกลุ่มนี้ต้องอ้างคู่กับ baseline ของงวดเดียวกันเสมอ',
    'week_current', case
      when (v_cur->>'n')::int >= c_min_n then jsonb_build_object(
        'available', true, 'period', v_wk_cur, 'n', (v_cur->>'n')::int,
        'win_pct',  round((v_cur->>'win_frequency_pct')::numeric, 1),
        'mean_pct', round((v_cur->>'mean_pct')::numeric, 3))
      else jsonb_build_object('available', false, 'period', v_wk_cur,
        'n', coalesce((v_cur->>'n')::int, 0),
        'reason', format('มีข้อมูลเพียง %s ครั้ง ต่ำกว่าเกณฑ์ %s ครั้ง',
                         coalesce((v_cur->>'n')::int, 0), c_min_n)) end,
    'week_next', case
      when (v_next->>'n')::int >= c_min_n then jsonb_build_object(
        'available', true, 'period', v_wk_next, 'n', (v_next->>'n')::int,
        'win_pct',  round((v_next->>'win_frequency_pct')::numeric, 1),
        'mean_pct', round((v_next->>'mean_pct')::numeric, 3))
      else jsonb_build_object('available', false, 'period', v_wk_next,
        'n', coalesce((v_next->>'n')::int, 0),
        'reason', format('มีข้อมูลเพียง %s ครั้ง ต่ำกว่าเกณฑ์ %s ครั้ง',
                         coalesce((v_next->>'n')::int, 0), c_min_n)) end,
    'baseline_week', v_bw,
    'month_next', case
      when not v_crossing then jsonb_build_object('available', false,
        'reason', 'สัปดาห์ถัดไปยังไม่ข้ามเดือน — สถิติรายเดือนออกเฉพาะรอบที่ข้ามเดือน')
      when (v_mon->>'n')::int >= c_min_n then jsonb_build_object(
        'available', true, 'period', v_new_month, 'n', (v_mon->>'n')::int,
        'win_pct',  round((v_mon->>'win_frequency_pct')::numeric, 1),
        'mean_pct', round((v_mon->>'mean_pct')::numeric, 3))
      else jsonb_build_object('available', false, 'period', v_new_month,
        'n', coalesce((v_mon->>'n')::int, 0),
        'reason', format('มีข้อมูลเพียง %s ครั้ง ต่ำกว่าเกณฑ์ %s ครั้ง',
                         coalesce((v_mon->>'n')::int, 0), c_min_n)) end,
    'baseline_month', case when v_crossing then v_bm
      else jsonb_build_object('available', false, 'reason', 'ไม่ได้ข้ามเดือน') end);
end
$function$;

CREATE OR REPLACE FUNCTION public.coverage_report(p_date date DEFAULT NULL::date)
 RETURNS TABLE(trade_date date, n_priced integer, baseline integer, pct numeric, is_complete boolean, reason text)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  c_min_pct       constant numeric := 98.0;  -- ต่ำกว่านี้ = ไม่ครบ (ยอมให้ขาด 1-2 กอง)
  c_baseline_days constant int     := 5;     -- จำนวนวันทำการก่อนหน้าที่ใช้หาค่ากลาง
  v_td   date;
  v_n    int;
  v_base numeric;
begin
  v_td := coalesce(p_date, (select max(o.date) from public.ohlcv_daily o));
  if v_td is null then
    trade_date := null; n_priced := 0; baseline := null; pct := null;
    is_complete := false; reason := 'ไม่มีข้อมูลราคาเลย';
    return next; return;
  end if;

  -- นับเฉพาะกองที่เปิดใช้งาน ผ่าน view instruments_active (ลืมกรอง is_active ไม่ได้)
  select count(*)::int into v_n
  from public.ohlcv_daily o
  join public.instruments_active i on i.id = o.instrument_id
  where o.date = v_td and o.close is not null;

  select percentile_cont(0.5) within group (order by d.n) into v_base
  from (
    select count(*)::numeric as n
    from public.ohlcv_daily o
    join public.instruments_active i on i.id = o.instrument_id
    where o.date < v_td and o.close is not null
    group by o.date
    order by o.date desc
    limit c_baseline_days
  ) d;

  trade_date := v_td;
  n_priced   := v_n;
  baseline   := round(v_base)::int;

  if v_base is null or v_base = 0 then
    -- วันแรกสุดของชุดข้อมูล ไม่มีอะไรให้เทียบ · ไม่ถือเป็นความผิด
    pct := null;
    is_complete := true;
    reason := format('ไม่มีวันก่อนหน้าให้เทียบ — ผ่านโดยปริยาย (%s กอง)', v_n);
  else
    pct := round(100.0 * v_n / v_base, 1);
    is_complete := pct >= c_min_pct;
    if is_complete then
      reason := format('ครบ — %s กอง จากค่าปกติ %s (%s%%)', v_n, round(v_base)::int, pct);
    else
      reason := format('ไม่ครบ — %s กอง จากค่าปกติ %s (%s%%) · ขั้นต่ำ %s%%',
                       v_n, round(v_base)::int, pct, c_min_pct);
    end if;
  end if;
  return next;
end
$function$;

CREATE OR REPLACE FUNCTION public.price_settle_time(p_date date)
 RETURNS timestamp with time zone
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- 16:00 น. ตามเวลานิวยอร์กของวัน D แล้วบวก 6 ชม.
  -- ⚠️ ค่าคู่เดียวกันอยู่ใน scripts/fetch_prices.py (SETTLE_*) — แก้ต้องแก้ทั้งสองที่
  select ((p_date + time '16:00') at time zone 'America/New_York') + interval '6 hours'
$function$;

CREATE OR REPLACE FUNCTION public.prices_settled(p_date date)
 RETURNS TABLE(is_settled boolean, n_bars integer, n_settled integer, settle_at timestamp with time zone, reason text)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  settle_at := public.price_settle_time(p_date);

  -- นับแบบเดียวกับ coverage_report: กองที่เปิดใช้ · close ไม่เป็น null
  select count(*)::int,
         count(*) filter (where o.fetched_at >= public.price_settle_time(p_date))::int
    into n_bars, n_settled
  from public.ohlcv_daily o
  join public.instruments_active i on i.id = o.instrument_id
  where o.date = p_date
    and o.close is not null;

  is_settled := n_bars > 0 and n_settled = n_bars;
  reason := case
    when n_bars = 0 then 'ไม่มีราคาของวันนั้น'
    else 'นิ่งแล้ว ' || n_settled || '/' || n_bars || ' กอง · ต้องถูกดึงหลัง '
         || to_char(settle_at at time zone 'UTC', 'YYYY-MM-DD HH24:MI') || ' UTC'
  end;
  return next;
end
$function$;

CREATE OR REPLACE FUNCTION public.data_as_of()
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with m as (select max(date) as as_of from public.ohlcv_daily)
  select jsonb_build_object(
    'as_of', m.as_of,
    'week_cutoff',  date_trunc('week',  m.as_of)::date,
    'month_cutoff', date_trunc('month', m.as_of)::date,
    'last_complete_week_start',  (date_trunc('week',  m.as_of) - interval '1 week')::date,
    'last_complete_month_start', (date_trunc('month', m.as_of) - interval '1 month')::date
  )
  from m;
$function$;

CREATE OR REPLACE FUNCTION public.data_health_overview()
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
with spy as (select id from public.instruments where ticker = 'SPY'),
cal as (
  select o.date from public.ohlcv_daily o, spy
  where o.instrument_id = spy.id and o.date > current_date - 400
),
as_of as (select max(date) as d from cal),
px as (
  select i.id as instrument_id,
         (select min(o.date) from public.ohlcv_daily o where o.instrument_id = i.id) as first_date,
         (select max(o.date) from public.ohlcv_daily o where o.instrument_id = i.id) as last_date,
         (select count(*) from public.ohlcv_daily o where o.instrument_id = i.id) as n_rows
  from public.instruments i where i.is_active
),
run_days as (
  select distinct on (f.instrument_id, (f.run_at at time zone 'UTC')::date)
    f.instrument_id, (f.run_at at time zone 'UTC')::date as run_day, f.status, f.message, f.run_at
  from public.fetch_log f
  where f.run_at >= now() - interval '30 days' and f.instrument_id is not null
  order by f.instrument_id, (f.run_at at time zone 'UTC')::date, f.run_at desc
),
ranked as (
  select rd.*, row_number() over (partition by rd.instrument_id order by rd.run_day desc) as rn,
         sum(case when rd.status = 'error' then 0 else 1 end)
           over (partition by rd.instrument_id order by rd.run_day desc
                 rows between unbounded preceding and current row) as non_err_so_far
  from run_days rd
),
latest as (
  select r.instrument_id, r.run_at as last_run_at, r.status as last_status, r.message as last_message
  from ranked r where r.rn = 1
),
streak as (
  select r.instrument_id, count(*) filter (where r.non_err_so_far = 0) as error_streak
  from ranked r group by r.instrument_id
),
inst as (
  select jsonb_agg(jsonb_build_object(
    'id', i.id, 'ticker', i.ticker, 'name', i.name, 'category', i.category,
    'first_date', p.first_date, 'last_date', p.last_date, 'rows', coalesce(p.n_rows, 0),
    'days_behind', (select count(*) from cal c where c.date > coalesce(p.last_date, '1900-01-01'::date)),
    'missing_1y', (select count(*) from cal c
                   where c.date > (select d from as_of) - 365
                     and c.date >= coalesce(p.first_date, '9999-12-31'::date)
                     and not exists (select 1 from public.ohlcv_daily o
                                     where o.instrument_id = i.id and o.date = c.date)),
    'last_run_at', l.last_run_at, 'last_status', l.last_status, 'last_message', l.last_message,
    'error_streak', coalesce(s.error_streak, 0)
  ) order by i.category, i.ticker) as j
  from public.instruments i
  left join px p on p.instrument_id = i.id
  left join latest l on l.instrument_id = i.id
  left join streak s on s.instrument_id = i.id
  where i.is_active
),
macro as (
  select jsonb_agg(jsonb_build_object(
    'series_id', m.series_id, 'first_date', m.first_date, 'last_date', m.last_date,
    'rows', m.n_rows, 'last_loaded_at', m.last_loaded_at) order by m.series_id) as j
  from (select series_id, min(date) as first_date, max(date) as last_date, count(*) as n_rows,
               max(created_at) as last_loaded_at
        from public.macro_series group by series_id) m
),
ev as (
  select jsonb_agg(jsonb_build_object(
    'code', t.code, 'name_th', t.name_th, 'source', t.source,
    'count', coalesce(e.n, 0), 'first_date', e.first_date,
    'last_past', e.last_past, 'next_date', e.next_date, 'updated_at', e.updated_at) order by t.sort_order) as j
  from public.event_types t
  left join (
    select event_type, count(*) as n, min(event_date) as first_date,
           max(event_date) filter (where event_date <= current_date) as last_past,
           min(event_date) filter (where event_date > current_date) as next_date,
           max(updated_at) as updated_at
    from public.market_events group by event_type) e on e.event_type = t.code
)
select jsonb_build_object(
  'as_of', (select d from as_of),
  'last_fetch_run', (select max(run_at) from public.fetch_log),
  'instruments', coalesce((select j from inst), '[]'::jsonb),
  'macro', coalesce((select j from macro), '[]'::jsonb),
  'events', coalesce((select j from ev), '[]'::jsonb)
);
$function$;

CREATE OR REPLACE FUNCTION public.market_events_between(p_types text[] DEFAULT NULL::text[], p_start date DEFAULT NULL::date, p_end date DEFAULT NULL::date)
 RETURNS TABLE(event_type text, event_date date, market_date date, is_future boolean, name_th text, name_en text, category text, show_default boolean, note text, status text, color text, event_name text, creator_email text, event_id bigint, group_id bigint, group_name text, end_date date)
 LANGUAGE sql
 STABLE
AS $function$
  WITH spy AS (SELECT id FROM public.instruments WHERE ticker = 'SPY'),
  bounds AS (
    SELECT (SELECT min(o.date) FROM public.ohlcv_daily o WHERE o.instrument_id = spy.id) AS first_d,
           (SELECT max(o.date) FROM public.ohlcv_daily o WHERE o.instrument_id = spy.id) AS last_d,
           spy.id AS spy_id FROM spy)
  SELECT e.event_type, e.event_date,
    CASE
      WHEN e.event_date < b.first_d THEN NULL
      WHEN e.event_date <= b.last_d THEN
        CASE WHEN t.nontrading_shift = 'prev'
          THEN (SELECT max(o.date) FROM public.ohlcv_daily o WHERE o.instrument_id = b.spy_id AND o.date <= e.event_date)
          ELSE (SELECT min(o.date) FROM public.ohlcv_daily o WHERE o.instrument_id = b.spy_id AND o.date >= e.event_date)
        END
      ELSE
        CASE extract(isodow FROM e.event_date)::int
          WHEN 6 THEN e.event_date + CASE WHEN t.nontrading_shift = 'prev' THEN -1 ELSE 2 END
          WHEN 7 THEN e.event_date + CASE WHEN t.nontrading_shift = 'prev' THEN -2 ELSE 1 END
          ELSE e.event_date
        END
    END AS market_date,
    e.event_date > b.last_d AS is_future,
    t.name_th, t.name_en, t.category, t.show_default, e.note, e.status, e.color,
    e.name AS event_name,
    CASE WHEN e.user_id IS NOT NULL THEN public.get_masked_email(e.user_id) END AS creator_email,
    e.id AS event_id,
    e.group_id, g.name AS group_name, e.end_date
  FROM public.market_events e
  JOIN public.event_types t ON t.code = e.event_type
  LEFT JOIN public.event_groups g ON g.id = e.group_id
  CROSS JOIN bounds b
  WHERE (p_types IS NULL OR e.event_type = ANY(p_types))
    AND (p_start IS NULL OR e.event_date >= p_start)
    AND (p_end IS NULL OR e.event_date <= p_end)
    AND (e.status = 'approved' OR e.user_id = auth.uid())
    AND (e.status = 'approved' OR e.expires_at IS NULL OR e.expires_at > now())
  ORDER BY e.event_date, t.sort_order;
$function$;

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
    and p.proname in ('trailing_returns','volume_anomaly','risk_metrics',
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
  rk as (select x.instrument_id iid, x.atr_pct, x.atr_pctile_1y, x.pos_52w, x.pct_from_high
         from ids, lateral public.risk_metrics(
           case when v_current then ids.a else array[-1]::bigint[] end) x),
  rk_g as (
    select case when not v_current then jsonb_build_object(
      'source','risk_metrics(active)','available',false,
      'reason','risk_metrics คำนวณ ณ วันล่าสุดเสมอ ไม่มีพารามิเตอร์วันที่ จึงไม่ใส่ในแผ่นย้อนหลัง เพื่อไม่ให้ค่าของวันนี้ถูกประทับเป็นค่าของวันในอดีต')
    else jsonb_build_object(
      'source','risk_metrics(active)','unit','pct','available',true,
      'keys',jsonb_build_array('atr_pct','atr_pctile_1y','pos_52w','pct_from_high'),
      'values',(select jsonb_object_agg(i.ticker,
                  jsonb_build_array(r.atr_pct,r.atr_pctile_1y,r.pos_52w,r.pct_from_high))
                from public.instruments_active i join rk r on r.iid=i.id)) end g),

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

-- สำเนาก่อนแก้ ไว้เป็นตัวเทียบ
CREATE OR REPLACE FUNCTION legacy.risk_metrics(p_instrument_ids bigint[] DEFAULT NULL::bigint[])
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
      and v.date >= current_date - interval '18 months'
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

CREATE OR REPLACE FUNCTION legacy.build_daily_facts(p_trade_date date DEFAULT NULL::date, p_force boolean DEFAULT false)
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
    and p.proname in ('trailing_returns','volume_anomaly','risk_metrics',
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
  rk as (select x.instrument_id iid, x.atr_pct, x.atr_pctile_1y, x.pos_52w, x.pct_from_high
         from ids, lateral legacy.risk_metrics(
           case when v_current then ids.a else array[-1]::bigint[] end) x),
  rk_g as (
    select case when not v_current then jsonb_build_object(
      'source','risk_metrics(active)','available',false,
      'reason','risk_metrics คำนวณ ณ วันล่าสุดเสมอ ไม่มีพารามิเตอร์วันที่ จึงไม่ใส่ในแผ่นย้อนหลัง เพื่อไม่ให้ค่าของวันนี้ถูกประทับเป็นค่าของวันในอดีต')
    else jsonb_build_object(
      'source','risk_metrics(active)','unit','pct','available',true,
      'keys',jsonb_build_array('atr_pct','atr_pctile_1y','pos_52w','pct_from_high'),
      'values',(select jsonb_object_agg(i.ticker,
                  jsonb_build_array(r.atr_pct,r.atr_pctile_1y,r.pos_52w,r.pct_from_high))
                from public.instruments_active i join rk r on r.iid=i.id)) end g),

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
