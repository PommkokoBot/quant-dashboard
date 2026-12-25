"""รายการจุดที่จะทุบ สำหรับชุด risk_as_of · ตัวขับ: tests/sql/mutate.py"""

RK = "lateral public.risk_metrics_as_of(ids.a, v_td) x),"

MUTANTS = [
    ("K1", "มองเห็นบาร์หลังวันที่ขอ (ค่าของวันนี้ถูกประทับเป็นของอดีต)",
     "      and (p_as_of is null or v.date <= p_as_of)\n", ""),
    ("K2", "ไม่รวมบาร์ของวันนั้นเอง", "v.date <= p_as_of)", "v.date < p_as_of)"),
    ("K3", "หน้าต่างนับจากวันนี้ ไม่ใช่วันที่ขอ", "coalesce(p_as_of, current_date) - interval", "current_date - interval"),
    ("K4", "ATR ใช้ 13 วันแทน 14 (ตรวจตัวเองในไฟล์ต้องหยุด)",
     "           avg(true_range) over (partition by instrument_id order by date rows between 13 preceding",
     "           avg(true_range) over (partition by instrument_id order by date rows between 12 preceding"),
    ("K5", "รวมกองที่ปิดใช้", "    where i.is_active\n      and (p_instrument_ids is null", "    where true\n      and (p_instrument_ids is null"),
    ("K6", "ตัวเดิมไม่ส่งรายชื่อกองต่อ (หน้าเว็บได้ครบทุกกองเสมอ)",
     "select * from public.risk_metrics_as_of(p_instrument_ids, null::date)", "select * from public.risk_metrics_as_of(null, null::date)"),
    ("K7", "แผ่นใช้ค่าล่าสุดแทนค่า ณ วันข้อมูล", RK, "lateral public.risk_metrics_as_of(ids.a, null) x),"),
    ("K8", "แผ่นยังบอกว่าไม่มี risk", "'unit','pct','available',true,", "'unit','pct','available',v_current,"),
    ("K9", "สลับช่องในแผ่น", "jsonb_build_array(r.atr_pct,r.atr_pctile_1y,r.pos_52w,r.pct_from_high)", "jsonb_build_array(r.atr_pctile_1y,r.atr_pct,r.pos_52w,r.pct_from_high)"),
    ("K10", "ลืม timeout ของ build_daily_facts (§7.4.1)", " SET statement_timeout TO '60s'\n", ""),
    ("K11", "ลายเซ็นสูตรในแผ่นไม่มีตัวใหม่", "'risk_metrics','risk_metrics_as_of',", "'risk_metrics',"),
    ("K12", "ใส่ค่าปริยายให้วันที่ (ลืมส่งวันที่แล้วเงียบ)", "risk_metrics_as_of(p_instrument_ids bigint[], p_as_of date)\n", "risk_metrics_as_of(p_instrument_ids bigint[], p_as_of date default null)\n"),
]
