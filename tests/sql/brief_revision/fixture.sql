-- จำลอง public.daily_brief ให้เหมือนของจริงทุกตัวอักษรเท่าที่วัดมาได้
do $$ begin
  if not exists (select 1 from pg_roles where rolname='anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname='authenticated') then create role authenticated nologin; end if;
  if not exists (select 1 from pg_roles where rolname='service_role') then create role service_role nologin bypassrls; end if;
end $$;
grant usage on schema public to anon, authenticated, service_role;

-- Supabase ตั้ง default privileges ไว้ ตารางใหม่ทุกตัวจึงได้สิทธิ์ครบอัตโนมัติ
-- (ตรวจของจริงแล้ว: daily_brief · instrument_snapshot · universe_member_snapshot
--  ให้ anon/authenticated/service_role ครบทั้ง 7 สิทธิ์)
-- RLS คือสิ่งเดียวที่กั้นจริง ฟิกซ์เจอร์จึงต้องจำลองข้อนี้ ไม่งั้นเทสต์ RLS
-- จะ "ผ่าน" เพราะสิทธิ์ตารางไม่มี ซึ่งเป็นการผ่านด้วยเหตุผลผิด
alter default privileges in schema public
  grant all on tables to anon, authenticated, service_role;

drop table if exists public.daily_brief cascade;
create table public.daily_brief (
  id             bigint generated always as identity primary key,
  trade_date     date not null,
  publish_date   date,
  body_th        text,
  body_json      jsonb,
  model          text,
  prompt_version text,
  status         text not null default 'held'
                 check (status in ('published','held','draft')),
  validation_log jsonb not null default '[]'::jsonb,
  created_at     timestamptz not null default now()
);
create unique index daily_brief_one_published_per_day
  on public.daily_brief (trade_date) where status = 'published';
create index daily_brief_trade_date_idx on public.daily_brief (trade_date desc);

alter table public.daily_brief enable row level security;
create policy daily_brief_anon_read_published on public.daily_brief
  for select to anon using (status = 'published');
create policy daily_brief_auth_read_all on public.daily_brief
  for select to authenticated using (true);

-- Supabase ให้สิทธิ์ตารางใหม่ครบทุกอย่างโดยอัตโนมัติ · RLS คือสิ่งเดียวที่กั้น
grant all on all tables in schema public to anon, authenticated, service_role;
