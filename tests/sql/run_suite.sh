#!/usr/bin/env bash
# รันชุดเทสต์ SQL หนึ่งชุด:  สร้างฐานเปล่า → โหลดฟิกซ์เจอร์ → รันไฟล์ส่งมอบ → รันเทสต์
#
#   ./tests/sql/run_suite.sh <ชื่อชุด> [ไฟล์ .sql ที่จะทดสอบ]
#
# ถ้าไม่ระบุไฟล์ จะอ่านจาก tests/sql/<ชื่อชุด>/target ซึ่งเก็บ path แบบนับจากรากของ repo
# (ตัวขับมิวแทนต์ส่งไฟล์ที่ถูกทุบแล้วเข้ามาทางพารามิเตอร์ที่สอง)
#
# ต่อฐานข้อมูลด้วยตัวแปรแวดล้อมมาตรฐานของ psql — PGHOST PGPORT PGUSER PGPASSWORD
# ค่าปริยายตั้งให้ตรงกับ service postgres ของ GitHub Actions
# บนเครื่องตัวเองให้ยก PostgreSQL ขึ้นแล้ว export ค่าให้ตรง
#
# exit 0 = เขียว · ไม่ใช่ 0 = แดง (เทสต์ทุกชุดฟ้องด้วย raise exception + ON_ERROR_STOP)
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/../.." && pwd)"

if [ $# -lt 1 ]; then
  echo "ใช้: $0 <ชื่อชุด> [ไฟล์ .sql]" >&2
  echo "ชุดที่มี: $(cd "$HERE" && ls -d */ | tr -d / | tr '\n' ' ')" >&2
  exit 64
fi

SUITE="$1"
SUITE_DIR="$HERE/$SUITE"
[ -d "$SUITE_DIR" ] || { echo "ไม่มีชุดชื่อ $SUITE ใน $HERE" >&2; exit 64; }

if [ $# -ge 2 ]; then
  SQLFILE="$2"
else
  SQLFILE="$REPO_ROOT/$(tr -d '[:space:]' < "$SUITE_DIR/target")"
fi
[ -f "$SQLFILE" ] || { echo "ไม่พบไฟล์ที่จะทดสอบ: $SQLFILE" >&2; exit 64; }

export PGHOST="${PGHOST:-127.0.0.1}"
export PGPORT="${PGPORT:-5432}"
export PGUSER="${PGUSER:-postgres}"
DB="${QD_TEST_DB:-qd_sqltest}"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT

psql -d postgres -X -q -c "drop database if exists ${DB}" -c "create database ${DB}" \
  > "$OUT/createdb.log" 2>&1 || { echo "สร้างฐานไม่ได้"; tail -5 "$OUT/createdb.log"; exit 9; }

P=(psql -d "$DB" -X -q -v ON_ERROR_STOP=1)

"${P[@]}" -f "$SUITE_DIR/fixture.sql" > "$OUT/fixture.log" 2>&1 \
  || { echo "FIXTURE FAILED"; tail -5 "$OUT/fixture.log"; exit 9; }

"${P[@]}" -f "$SQLFILE" > "$OUT/delivery.log" 2>&1 \
  || { echo "SQL FILE FAILED: $SQLFILE"; tail -5 "$OUT/delivery.log"; exit 8; }

# QD_RUN_TWICE=1 · รันไฟล์ส่งมอบซ้ำอีกรอบก่อนเข้าเทสต์
# ไฟล์ใน sql/ ถูกวางด้วยมือทุกไฟล์ "เผลอรันไปแล้วหรือเปล่า" จึงเป็นสภาพปกติ ไม่ใช่กรณีพิเศษ
# (ตัวชุดเทสต์เองรันซ้ำไม่ได้โดยตั้งใจ เพราะมันแก้ข้อมูลระหว่างทางเพื่อทดสอบการเปลี่ยนแปลง
#  สิ่งที่ต้องรันซ้ำได้คือไฟล์ส่งมอบ)
if [ "${QD_RUN_TWICE:-0}" = "1" ]; then
  "${P[@]}" -f "$SQLFILE" > "$OUT/delivery2.log" 2>&1 \
    || { echo "SQL FILE FAILED ON SECOND RUN: $SQLFILE"; tail -5 "$OUT/delivery2.log"; exit 8; }
fi

"${P[@]}" -f "$SUITE_DIR/tests.sql" > "$OUT/tests.log" 2>&1
rc=$?

if [ $rc -ne 0 ]; then
  grep -E "ERROR|FAIL|❌" "$OUT/tests.log" | head -3
else
  # บรรทัดสรุปของชุดเทสต์ (ถ้ามี) เพื่อให้เห็นว่ารันจริงกี่ข้อ ไม่ใช่แค่ exit 0
  tail -2 "$OUT/tests.log" | sed '/^$/d'
fi
exit $rc
