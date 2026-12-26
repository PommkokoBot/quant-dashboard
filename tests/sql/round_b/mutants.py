"""รายการจุดที่จะทุบ สำหรับชุด round_b · ตัวขับ: tests/sql/mutate.py"""

MUTANTS = [
    ("B1", "Breadth ยังนับพันธบัตร", "not in ('bond', 'currency')", "not in ('currency')"),
    ("B2", "Breadth ยังนับค่าเงิน", "not in ('bond', 'currency')", "not in ('bond')"),
    ("B3", "Breadth ตัดกองอื่นไปด้วย", "not in ('bond', 'currency')", "not in ('bond', 'currency', 'commodity')"),
    ("B4", "Breadth รวมกองที่ปิดใช้", "    where i.is_active\n      -- มติ 53", "    where true\n      -- มติ 53"),
    ("D1", "ปันผลพันธบัตรยังทำให้ด่านดังทุกต้นเดือน", "case when x.category = 'bond' and", "case when false and"),
    ("D2", "ยอมให้ทุกหมวด (EWT 15 ธ.ค. จะหลุด)", "case when x.category = 'bond' and", "case when true and"),
    ("D3", "พันธบัตรไม่ถูกตรวจเลย", "then x.price_r1 else x.total_r1 end", "then x.r1 else x.total_r1 end"),
    ("C1", "ไม่มีหมวด currency ในกฎ", "'bond', 'reit', 'currency'));", "'bond', 'reit'));"),
    ("C2", "ถอดกฎหมวดทิ้ง", "  check (category in ('broad_market', 'us_sector', 'thematic', 'commodity', 'thai', 'bond', 'reit', 'currency'));", "  check (true);"),
    ("U1", "bond_fx ไม่มีเงินเยน (ตรวจตัวเองในไฟล์ต้องหยุด)", "  ('bond_fx', 'UUP', 2001, 'ดอลลาร์สหรัฐ'),\n  ('bond_fx', 'FXY', 2002, 'เงินเยน')", "  ('bond_fx', 'UUP', 2001, 'ดอลลาร์สหรัฐ')"),
    ("U2", "ค่าเงินขึ้นก่อนพันธบัตร", "'UUP', 2001,", "'UUP', 1,"),
    ("I1", "กองใหม่อยู่ผิดหมวด", "'broad_market', 'US Large Cap Equal Weight'", "'thematic', 'US Large Cap Equal Weight'"),
    ("I2", "กองใหม่ถูกเพิ่มแบบปิดใช้ (ตรวจตัวเองในไฟล์ต้องหยุด)", "v.theme, 'US', true", "v.theme, 'US', false"),
    ("I3", "ตกไปหนึ่งกอง (ตรวจตัวเองในไฟล์ต้องหยุด)", "    ('GDX', 'VanEck Gold Miners ETF', 'thematic', 'Gold Miners'),\n", ""),
    ("P1", "search_path ของ breadth_series หาย", " STABLE\n SET search_path TO 'public', 'pg_temp'\nAS $function$", " STABLE\nAS $function$"),
]
