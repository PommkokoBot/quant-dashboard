"""รายการจุดที่จะทุบ สำหรับชุด n1_settle

แต่ละรายการคือ (ชื่อ, ทุบอะไร, จุดยึดที่ต้องเจอ "หนึ่งที่เท่านั้น", ของที่เอาไปแทน)
ตัวขับอยู่ที่ tests/sql/mutate.py — มันจะรายงาน BROKEN ถ้าจุดยึดหาไม่เจอหรือเจอหลายที่
"""

MUTANTS = [
    (
        'S1',
        'เวลาปิดตลาดผิด: 16:00 → 15:00',
        "select ((p_date + time '16:00') at time zone 'America/New_York') + interval '6 hours'",
        "select ((p_date + time '15:00') at time zone 'America/New_York') + interval '6 hours'",
    ),
    (
        'S2',
        'ไม่สนเขตเวลา (ใช้ UTC แทนนิวยอร์ก) — DST และเวลานิ่งเพี้ยนทั้งปี',
        "select ((p_date + time '16:00') at time zone 'America/New_York') + interval '6 hours'",
        "select ((p_date + time '16:00') at time zone 'UTC') + interval '6 hours'",
    ),
    (
        'S3',
        'ระยะรอ 6 → 1 ชม.',
        "at time zone 'America/New_York') + interval '6 hours'",
        "at time zone 'America/New_York') + interval '1 hours'",
    ),
    (
        'S4',
        'ยอม 98% แทนครบทุกแถว',
        "  is_settled := n_bars > 0 and n_settled = n_bars;",
        "  is_settled := n_bars > 0 and n_settled >= n_bars * 0.98;",
    ),
    (
        'S5',
        'วันที่ไม่มีบาร์นับว่านิ่ง',
        "  is_settled := n_bars > 0 and n_settled = n_bars;",
        "  is_settled := n_settled = n_bars;",
    ),
    (
        'S6',
        'นับ fetched_at null เป็นนิ่ง',
        "         count(*) filter (where o.fetched_at >= public.price_settle_time(p_date))::int",
        "         count(*) filter (where o.fetched_at is null or o.fetched_at >= public.price_settle_time(p_date))::int",
    ),
    (
        'S7',
        'ขอบเวลา > แทน >=',
        "         count(*) filter (where o.fetched_at >= public.price_settle_time(p_date))::int",
        "         count(*) filter (where o.fetched_at > public.price_settle_time(p_date))::int",
    ),
    (
        'S8',
        'นับกองที่ปิดใช้ด้วย',
        "  join public.instruments_active i on i.id = o.instrument_id\n  where o.date = p_date\n    and o.close is not null;",
        "  join public.instruments i on i.id = o.instrument_id\n  where o.date = p_date\n    and o.close is not null;",
    ),
    (
        'S9',
        'นับบาร์ที่ close เป็น null ด้วย (นับไม่ตรงกับ coverage_report)',
        "  where o.date = p_date\n    and o.close is not null;",
        "  where o.date = p_date;",
    ),
    (
        'S10',
        'ถอดด่านออกจาก build_daily_facts',
        "  if not coalesce(v_set_ok, false) then\n    trade_date := v_td; created := false; n_groups := 0;\n    reason := 'ราคายังไม่นิ่ง",
        "  if false then\n    trade_date := v_td; created := false; n_groups := 0;\n    reason := 'ราคายังไม่นิ่ง",
    ),
    (
        'S11',
        'p_force ข้ามด่านราคานิ่งได้',
        "  if not coalesce(v_set_ok, false) then",
        "  if not p_force and not coalesce(v_set_ok, false) then",
    ),
    (
        'S12',
        'เปลี่ยนคำขึ้นต้นของเหตุผล (brief.py แยก "ปฏิเสธตามการออกแบบ" ด้วยคำนี้)',
        "    reason := 'ราคายังไม่นิ่ง · ' || coalesce(v_set_why",
        "    reason := 'ราคาไม่นิ่ง · ' || coalesce(v_set_why",
    ),
    (
        'S13',
        'ลืม SET statement_timeout ตอน create or replace (§7.4.1)',
        " SET search_path TO 'public', 'pg_temp'\n SET statement_timeout TO '60s'\nAS $function$",
        " SET search_path TO 'public', 'pg_temp'\nAS $function$",
    ),
    (
        'S14',
        'trigger เก็บสำเนาแม้เนื้อแผ่นไม่เปลี่ยน',
        "     and old.facts         is not distinct from new.facts\n     and old.facts_version is not distinct from new.facts_version\n  then\n    return new;",
        "     and false\n  then\n    return new;",
    ),
    (
        'S15',
        'trigger ไม่สนการเปลี่ยน facts_version',
        "     and old.facts_version is not distinct from new.facts_version\n",
        "",
    ),
    (
        'S16',
        'เก็บฉบับใหม่แทนฉบับเดิม',
        "    old.trade_date, old.facts, old.facts_version, old.generated_at, lower(tg_op));",
        "    new.trade_date, new.facts, new.facts_version, new.generated_at, lower(tg_op));",
    ),
    (
        'S17',
        'trigger ไม่ทำงานตอนลบ',
        "  before update or delete on public.daily_facts",
        "  before update on public.daily_facts",
    ),
    (
        'S18',
        'ลืมเปิด RLS ของคลัง',
        "alter table public.daily_facts_revision enable row level security;",
        "",
    ),
    (
        'S19',
        'policy เปิดให้ anon อ่านคลัง',
        "      for select to authenticated using (true);\n  end if;\nend $$;",
        "      for select to authenticated, anon using (true);\n  end if;\nend $$;",
    ),
    (
        'S20',
        'facts_drift เทียบเฉพาะกองที่เปิดใช้ (แผ่นเก่ามีกองที่ปิดไปแล้ว)',
        "    select i.id, i.ticker from public.instruments i\n    where i.ticker in (select distinct fr.tk from fr)),",
        "    select i.id, i.ticker from public.instruments_active i\n    where i.ticker in (select distinct fr.tk from fr)),",
    ),
    (
        'S21',
        'facts_drift ไม่ใช้เกณฑ์ที่ส่งมา',
        "           count(*) filter (where abs(cmp.r1 - cmp.now_r1) > p_tol_pp) as nd,",
        "           count(*) filter (where abs(cmp.r1 - cmp.now_r1) > 0.05) as nd,",
    ),
    (
        'S22',
        'facts_drift เรียงจากแผ่นเก่าแทนแผ่นล่าสุด',
        "    order by f.trade_date desc\n    limit greatest(coalesce(p_sheets, 5), 1)),",
        "    order by f.trade_date\n    limit greatest(coalesce(p_sheets, 5), 1)),",
    ),
    (
        'S23',
        'facts_drift มีค่าปริยายของเกณฑ์ซ่อนอยู่',
        "create or replace function public.facts_drift(p_sheets integer, p_tol_pp double precision)",
        "create or replace function public.facts_drift(p_sheets integer, p_tol_pp double precision default 0.05)",
    ),
    (
        'S24',
        'facts_drift ใช้ส่วนต่างแบบไม่ abs (นับแค่ฝั่งเดียว)',
        "           count(*) filter (where abs(cmp.r1 - cmp.now_r1) > p_tol_pp) as nd,",
        "           count(*) filter (where (cmp.r1 - cmp.now_r1) > p_tol_pp) as nd,",
    ),
]
