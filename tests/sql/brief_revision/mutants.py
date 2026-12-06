"""รายการจุดที่จะทุบ สำหรับชุด brief_revision

แต่ละรายการคือ (ชื่อ, ทุบอะไร, จุดยึดที่ต้องเจอ "หนึ่งที่เท่านั้น", ของที่เอาไปแทน)
ตัวขับอยู่ที่ tests/sql/mutate.py — มันจะรายงาน BROKEN ถ้าจุดยึดหาไม่เจอหรือเจอหลายที่
"""

MUTANTS = [
    (
        'M1',
        'เทียบค่าแบบไม่ null-safe (is not distinct from -> =) (เทสต์ที่ควรจับ: T6)',
        'is not distinct from new.body_json',
        '= new.body_json',
    ),
    (
        'M2',
        'ถอดด่านกันซ้ำ (แก้แล้วเนื้อหาไม่เปลี่ยน ก็ยังเก็บสำเนา) (เทสต์ที่ควรจับ: T2)',
        'then\n    return new;\n  end if;',
        'then\n    null;\n  end if;',
    ),
    (
        'M3',
        'เก็บฉบับใหม่แทนฉบับเดิม (old -> new ใน insert) (เทสต์ที่ควรจับ: T1)',
        'old.id, old.trade_date, old.publish_date, old.body_th, old.body_json,',
        'new.id, new.trade_date, new.publish_date, new.body_th, new.body_json,',
    ),
    (
        'M4',
        'created_at ใช้เวลาปัจจุบันแทนเวลาต้นฉบับ (เทสต์ที่ควรจับ: T7)',
        'old.created_at,',
        'now(),',
    ),
    (
        'M5',
        'ถอดการคืนค่า old ตอน delete (แถวจะไม่ถูกลบจริง) (เทสต์ที่ควรจับ: T4)',
        "if tg_op = 'DELETE' then\n    return old;\n  end if;",
        'null;',
    ),
    (
        'M6',
        "archived_reason ตรึงเป็น 'update' ตลอด (ไม่แยก delete) (เทสต์ที่ควรจับ: T4)",
        'lower(tg_op)',
        "'update'",
    ),
    (
        'M7',
        'ทริกเกอร์ระดับคำสั่งแทนระดับแถว (เทสต์ที่ควรจับ: T1)',
        'for each row execute function public.archive_daily_brief();',
        'for each statement execute function public.archive_daily_brief();',
    ),
    (
        'M8',
        'เปิด policy ให้ authenticated เขียนตารางคลังได้ (เทสต์ที่ควรจับ: T9)',
        'for select to authenticated using (true);',
        'for all to authenticated using (true) with check (true);',
    ),
    (
        'M9',
        'ลืมเปิด RLS ตารางคลัง (anon จะมองเห็นข้อมูล) (เทสต์ที่ควรจับ: T9)',
        'alter table public.daily_brief_revision enable row level security;',
        '-- (mutant: ไม่เปิด RLS)',
    ),
    (
        'M10',
        'ทริกเกอร์ไม่ดัก delete (เทสต์ที่ควรจับ: T4)',
        '  before update or delete on public.daily_brief\n  for each row',
        '  before update on public.daily_brief\n  for each row',
    ),
]
