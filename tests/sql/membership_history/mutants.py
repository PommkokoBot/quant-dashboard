"""รายการจุดที่จะทุบ สำหรับชุด membership_history

แต่ละรายการคือ (ชื่อ, ทุบอะไร, จุดยึดที่ต้องเจอ "หนึ่งที่เท่านั้น", ของที่เอาไปแทน)
ตัวขับอยู่ที่ tests/sql/mutate.py — มันจะรายงาน BROKEN ถ้าจุดยึดหาไม่เจอหรือเจอหลายที่
"""

MUTANTS = [
    (
        'M1',
        'ฆ่ากิ่ง removed ของ instrument_changes — กองที่หายไปจะไม่ถูกรายงาน',
        "    'removed'::text AS change_kind,\n    NULL::text AS field,\n    NULL::text AS old_value,\n    NULL::text AS new_value\n   FROM pair r\n  WHERE r.in_prev AND NOT r.in_cur\nUNION ALL\n SELECT r.cur_date AS snapshot_date,\n    r.prev_date,\n    r.instrument_id,",
        "    'removed'::text AS change_kind,\n    NULL::text AS field,\n    NULL::text AS old_value,\n    NULL::text AS new_value\n   FROM pair r\n  WHERE r.in_prev AND NOT r.in_cur AND false\nUNION ALL\n SELECT r.cur_date AS snapshot_date,\n    r.prev_date,\n    r.instrument_id,",
    ),
    (
        'M2',
        'เทียบค่าด้วย <> แทน IS DISTINCT FROM — ฟิลด์ที่เปลี่ยนเป็น/จาก null จะเงียบ',
        "('is_active'::text,r.p_is_active::text,r.c_is_active::text)) f(field, old_value, new_value)\n  WHERE r.in_cur AND r.in_prev AND f.old_value IS DISTINCT FROM f.new_value;",
        "('is_active'::text,r.p_is_active::text,r.c_is_active::text)) f(field, old_value, new_value)\n  WHERE r.in_cur AND r.in_prev AND f.old_value <> f.new_value;",
    ),
    (
        'M3',
        'ปล่อยให้วันแรกสุด (ที่ไม่มีวันก่อนหน้า) หลุดเข้ามาเป็นการเปลี่ยนแปลง',
        '                          WHERE b.snapshot_date = d.prev_date) p ON p.instrument_id = c.instrument_id) x\n          WHERE d.prev_date IS NOT NULL',
        '                          WHERE b.snapshot_date = d.prev_date) p ON p.instrument_id = c.instrument_id) x\n          WHERE true',
    ),
    (
        'M4',
        "ถอดด่าน 'ครั้งแรกชนะ' — ถ่ายซ้ำวันเดิมจะเขียนทับได้",
        '  if exists (select 1 from public.instrument_snapshot      s where s.snapshot_date = v_d)\n  or exists (select 1 from public.universe_def_snapshot    s where s.snapshot_date = v_d)\n  or exists (select 1 from public.universe_member_snapshot s where s.snapshot_date = v_d) then',
        '  if false then',
    ),
    (
        'M5',
        'ถ่ายเฉพาะกองที่ยังเปิดใช้งาน — กองที่ถูกปิดจะหายจากประวัติ ซึ่งคือ survivorship bias ที่รอบนี้ตั้งใจกัน',
        '  select v_d, i.id, i.ticker, i.name, i.category, i.theme, i.market, i.is_active\n  from public.instruments i;',
        '  select v_d, i.id, i.ticker, i.name, i.category, i.theme, i.market, i.is_active\n  from public.instruments i where i.is_active;',
    ),
    (
        'M6',
        'เลื่อนเวลา cron ไปหนึ่งชั่วโมง',
        "  '20 1 * * *',",
        "  '20 2 * * *',",
    ),
    (
        'M7',
        'ไม่ถ่ายนิยาม universe เลย',
        '  select v_d, d.universe, d.label_th, d.base_category, d.note\n  from public.universe_def d;',
        '  select v_d, d.universe, d.label_th, d.base_category, d.note\n  from public.universe_def d where false;',
    ),
    (
        'M8',
        'ถอด security_invoker ของ instrument_changes — view กลายเป็นประตูหลังที่ข้าม RLS (ความผิดจริงที่เกิดตอนประกอบไฟล์ใหม่ 2 ธ.ค. เพราะ pg_get_viewdef ไม่คืน reloptions)',
        'create or replace view public.instrument_changes with (security_invoker = true) as',
        'create or replace view public.instrument_changes as',
    ),
    (
        'M9',
        'ตัดการถ่ายรูปใบแรกท้ายไฟล์ทิ้ง — ของจะครบแต่ประวัติว่างเปล่า (ความผิดจริงข้อที่สองของ 2 ธ.ค.)',
        'select * from public.snapshot_membership();',
        '-- (ตัดทิ้งโดยมิวแทนต์)',
    ),
]
