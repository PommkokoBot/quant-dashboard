#!/usr/bin/env python3
"""พิสูจน์ว่าชุดเทสต์ SQL "แดงได้" — ทุบไฟล์ส่งมอบทีละจุดแล้วบังคับว่าต้องมีเทสต์จับได้ทุกตัว

    python3 tests/sql/mutate.py <ชื่อชุด>

อ่านรายการจุดที่จะทุบจาก tests/sql/<ชื่อชุด>/mutants.py แล้วเรียก run_suite.sh
ด้วยไฟล์ที่ถูกทุบแล้ว · ต่อฐานข้อมูลด้วยตัวแปรแวดล้อมของ psql เหมือน run_suite.sh

กติกาสามข้อที่สคริปต์นี้บังคับ (มาจาก claude/lessons.md ข้อ 3):

  1. **ทุบไฟล์ที่กำลังจะส่งจริง** ไม่ใช่สำเนาหรือไฟล์รุ่นก่อน — path มาจาก
     tests/sql/<ชุด>/target ซึ่งชี้ไฟล์เดียวกับที่ CI เอาไปรัน
  2. **นับจุดยึดก่อนแทนที่** ถ้าไม่เจอหรือเจอหลายที่ ให้รายงาน BROKEN
     ไม่ใช่ปล่อยให้การทุบที่ไม่โดนอะไรเลยถูกนับว่า "จับได้"
  3. **ต้องเขียวก่อนเริ่มทุบ** ถ้า baseline แดง ผลของมิวแทนต์ไม่มีความหมาย

exit 0 = จับได้ครบทุกตัว · ไม่ใช่ 0 = มีตัวหลุด หรือจุดยึดพัง หรือ baseline แดง
"""
from __future__ import annotations

import importlib.util
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO_ROOT = HERE.parent.parent
RUNNER = HERE / "run_suite.sh"


def load_mutants(suite_dir: Path):
    path = suite_dir / "mutants.py"
    spec = importlib.util.spec_from_file_location(f"mutants_{suite_dir.name}", path)
    if spec is None or spec.loader is None:
        raise SystemExit(f"อ่าน {path} ไม่ได้")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.MUTANTS


def run(suite: str, sqlfile: Path | None = None) -> subprocess.CompletedProcess:
    # เรียกผ่าน bash เสมอ ไม่พึ่งบิต executable — ไฟล์ชุดนี้เดินทางผ่าน zip บน Windows
    args = ["bash", str(RUNNER), suite]
    if sqlfile is not None:
        args.append(str(sqlfile))
    return subprocess.run(args, capture_output=True, text=True)


def main() -> int:
    if len(sys.argv) < 2:
        suites = sorted(p.name for p in HERE.iterdir() if (p / "mutants.py").exists())
        print(f"ใช้: python3 {Path(__file__).name} <ชื่อชุด>\nชุดที่มี: {', '.join(suites)}")
        return 64

    suite = sys.argv[1]
    suite_dir = HERE / suite
    if not (suite_dir / "mutants.py").exists():
        print(f"ไม่มีชุดชื่อ {suite}")
        return 64

    target = REPO_ROOT / (suite_dir / "target").read_text(encoding="utf-8").strip()
    base = target.read_text(encoding="utf-8")
    mutants = load_mutants(suite_dir)

    print(f"ชุด {suite} · ไฟล์ที่ทุบ {target.relative_to(REPO_ROOT)} · {len(mutants)} จุด")

    baseline = run(suite)
    if baseline.returncode != 0:
        print("BASELINE แดง — หยุด ไม่ต้องรันมิวแทนต์")
        print((baseline.stdout + baseline.stderr).strip()[-600:])
        return 2
    print("baseline เขียว · เริ่มทุบ\n")

    work = Path(sys.argv[2]) if len(sys.argv) > 2 else Path("/tmp") / f"mutants_{suite}"
    work.mkdir(parents=True, exist_ok=True)

    caught = broken = slipped = 0
    for name, what, anchor, repl in mutants:
        hits = base.count(anchor)
        if hits != 1:
            print(f"{name:4} BROKEN  จุดยึดเจอ {hits} ที่ (ต้องเจอ 1) — {what[:60]}")
            broken += 1
            continue
        path = work / f"{name}{target.suffix}"
        path.write_text(base.replace(anchor, repl), encoding="utf-8")
        res = run(suite, path)
        if res.returncode != 0:
            first = next(
                (ln.strip() for ln in (res.stdout + res.stderr).splitlines() if ln.strip()),
                "(ไม่มีรายละเอียด)",
            )
            print(f"{name:4} จับได้   {what[:50]:<50} → {first[:90]}")
            caught += 1
        else:
            print(f"{name:4} หลุด !!  {what}")
            slipped += 1

    print(f"\nจับได้ {caught} จาก {len(mutants)} · หลุด {slipped} · จุดยึดพัง {broken}")
    return 0 if caught == len(mutants) else 1


if __name__ == "__main__":
    sys.exit(main())
