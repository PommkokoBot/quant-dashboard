# ชุดเทสต์ของไฟล์ใน `sql/`

ทุกไฟล์ใน `sql/` ของ repo นี้ถูกวางด้วยมือใน Supabase SQL Editor ไม่ได้ผ่าน
migration tool และไม่ได้ผ่าน git ตอนรัน · โฟลเดอร์นี้คือที่ที่พิสูจน์ว่าไฟล์พวกนั้น
ทำสิ่งที่มันบอกว่าทำ **ก่อน** จะถูกวาง ไม่ใช่หลัง

## รันเองบนเครื่อง

ต้องมี PostgreSQL สักตัวให้ต่อ แล้วตั้งตัวแปรแวดล้อมมาตรฐานของ `psql`

```bash
export PGHOST=127.0.0.1 PGPORT=5432 PGUSER=postgres PGPASSWORD=...

bash ./tests/sql/run_suite.sh membership_history     # สร้างฐาน → fixture → ไฟล์จริง → assert
bash ./tests/sql/run_suite.sh brief_revision
bash ./tests/sql/run_suite.sh watchdog_1b
bash ./tests/sql/run_suite.sh n1_settle
bash ./tests/sql/run_suite.sh risk_as_of
bash ./tests/sql/run_suite.sh round_b

QD_RUN_TWICE=1 bash ./tests/sql/run_suite.sh membership_history   # พิสูจน์ว่ารันไฟล์ซ้ำแล้วไม่เปลี่ยนอะไร

python3 tests/sql/mutate.py membership_history  # พิสูจน์ว่าชุดเทสต์ "แดงได้"
python3 tests/sql/mutate.py brief_revision
python3 tests/sql/mutate.py watchdog_1b
python3 tests/sql/mutate.py n1_settle
python3 tests/sql/mutate.py risk_as_of
python3 tests/sql/mutate.py round_b
```

ทุกที่เรียกผ่าน `bash` โดยตั้งใจ เพราะไฟล์ชุดนี้เดินทางผ่าน zip บน Windows ซึ่งไม่เก็บบิต executable

`run_suite.sh` สร้างฐานชื่อ `qd_sqltest` ใหม่ทุกครั้ง (เปลี่ยนได้ด้วย `QD_TEST_DB`)
และ **ลบของเดิมทิ้งก่อนเสมอ** — อย่าชี้ไปที่ฐานที่มีของจริง

## ชุดที่มี

| ชุด | ทดสอบไฟล์ | assert | มิวแทนต์ |
|---|---|---|---|
| `membership_history` | `sql/2026-11-17_membership_history.sql` | 37 (T1-T10) | 9 |
| `brief_revision` | `sql/2026-11-17_brief_revision.sql` | 20 กลุ่ม (T1-T10) | 10 |
| `watchdog_1b` | `sql/2026-12-25_watchdog_1b.sql` | 12 กลุ่ม (T1-T11 + T11b) | 12 |
| `n1_settle` | `sql/2026-12-25_n1_settled_prices.sql` | 19 กลุ่ม (T1-T18 + T4b) | 24 |
| `risk_as_of` | `sql/2026-12-25_risk_as_of.sql` | 7 กลุ่ม (R1-R7) | 12 |
| `round_b` | `sql/2026-12-26_round_b_new_funds.sql` | 5 กลุ่ม (T1-T5) | 15 |

ไฟล์ที่ชุดหนึ่งจะทดสอบ เขียนไว้ในไฟล์ `target` ของชุดนั้น เป็น path นับจากรากของ repo
ตัวขับมิวแทนต์อ่านจากไฟล์เดียวกัน **จึงทุบไฟล์ตัวเดียวกับที่ CI เอาไปรันเสมอ**

## กติกาสี่ข้อของที่นี่ อย่าผ่อน

1. **ไฟล์ส่งมอบต้องรันได้ทั้งไฟล์โดยไม่แก้แม้แต่ตัวอักษรเดียว** — ถ้าต้องตัดบรรทัดไหนออก
   ก่อนรัน สิ่งที่ทดสอบจะไม่ใช่สิ่งที่วางลงของจริง · ของที่เครื่องทดสอบไม่มี (เช่น `pg_cron`)
   ให้ **ฟิกซ์เจอร์สตับไว้ในสกีมาของมันเอง** ห้ามใส่ด่านเช็คไว้ในไฟล์ส่งมอบ
2. **ด่านทุกตัวต้องมีคู่ทดสอบสองข้าง** — สภาพที่ควรผ่านต้องผ่าน และสภาพที่ควรตกต้องตก ·
   ด่านที่แดงทุกกรณีผ่านการทดสอบ "แดงได้" อย่างสบาย
3. **มิวแทนต์ต้องทุบไฟล์ที่กำลังจะส่งจริง** และตัวขับต้องนับจุดยึดก่อนแทนที่ ·
   ถ้าหาไม่เจอหรือเจอหลายที่ ให้รายงาน `BROKEN` ไม่ใช่ปล่อยให้การทุบที่ไม่โดนอะไรเลย
   ถูกนับว่า "จับได้"
4. **เพิ่มชุดใหม่ ต้องเพิ่มสเตปใน `.github/workflows/sql-tests.yml` ด้วย** —
   ด่านที่รันแต่บนเครื่องคนเขียน ไม่ได้เฝ้าอะไรในวันที่คนอื่นแก้

## ข้อจำกัดที่ต้องรู้

- **เวอร์ชันไม่เท่าของจริงเสมอไป** CI ตรึง `postgres:17` ให้ตรง production (17.6)
  แต่แซนด์บ็อกซ์ที่ใช้เขียนชุดเทสต์พวกนี้มีแต่ 16 · ผลที่เคยวัด: `pg_get_viewdef`
  ของ 16 กับ 17 ให้ข้อความเหมือนกันทุกไบต์สำหรับ view ของ `membership_history`
  แต่ไม่ได้แปลว่าจะเหมือนกันทุกกรณี
- **ของที่สตับไว้ไม่ได้ถูกทดสอบ** — `cron.schedule` ในฟิกซ์เจอร์เป็นตัวปลอมที่แค่
  บันทึกว่าถูกเรียกด้วยอะไร มันไม่ได้พิสูจน์ว่า pg_cron จริงจะรับค่านั้น
- **พฤติกรรมที่ขึ้นกับ role และเส้นทางที่เรียก จำลองที่นี่ไม่ได้** (PostgREST, `auth.uid()`,
  service_role) · รอบที่แตะของพวกนั้นต้องซ้อมบนฐานจริงครอบด้วย
  `begin … raise exception` แล้วตรวจหลัง rollback ว่าสถานะกลับที่เดิม
