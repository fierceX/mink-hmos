#!/usr/bin/env python3
"""冷启动测量：从 `aa force-stop` + `aa start` 采集一串打点，输出分段耗时。

依赖应用里的临时打点（见 docs/performance.md「怎么复现」）。打点用
`console.error`，因为 release 构建会把 ArkTS 的 info 级日志整个吞掉。

用法：
    python3 scripts/coldstart.py                 # 默认 10 次，自动选设备
    python3 scripts/coldstart.py 20              # 20 次
    python3 scripts/coldstart.py 10 192.168.3.174:41843

只用标准库，靠 `hdc` 与本机 `date`；不需要 root，也不改设备状态
（每轮 force-stop 后重新拉起，结束时应用处于运行态）。
"""

from __future__ import annotations

import re
import statistics
import subprocess
import sys
import time

BUNDLE = "com.fiercex.mink"
ABILITY = "EntryAbility"
WAIT_SECS = 8.0

# 打点的顺序就是时间顺序；统计表按这个顺序输出。
MARKERS = [
    "ability:onCreate",
    "ability:windowStageCreate",
    "aboutToAppear",
    "boot:start",
    "iec:done",
    "server:ready",
    "url:set",
    "web:controllerAttached",
    "web:pageBegin",
    "web:pageEnd",
    "web:firstContentfulPaint",
]

LINE = re.compile(r"^\d{2}-\d{2} (\d{2}:\d{2}:\d{2}\.\d{3})\s+(\d+)\s")

DEVICE: list[str] = []


def hdc(cmd: str, timeout: float = 30.0) -> str:
    argv = ["hdc"] + (["-t", DEVICE[0]] if DEVICE else []) + ["shell", cmd]
    try:
        done = subprocess.run(
            argv, capture_output=True, text=True, errors="replace", timeout=timeout
        )
    except subprocess.TimeoutExpired:
        return ""
    return done.stdout.replace("\r", "")


def ms_of(stamp: str) -> int:
    """`HH:MM:SS.mmm` → 当日毫秒。跨天不处理：一轮测量不会跨零点。"""
    hh, mm, rest = stamp.split(":")
    ss, mmm = rest.split(".")
    return ((int(hh) * 60 + int(mm)) * 60 + int(ss)) * 1000 + int(mmm)


def collect(pid: str, since: int) -> tuple[dict[str, int], int | None, bool]:
    """取该 pid 在 `since` 之后的打点；同时返回最早的日志行（进程创建代理）。

    hilog 是环形缓冲，同一个 pid 号会被复用，所以必须用时间窗把旧进程的行
    挡掉——否则「进程创建」会取到几分钟前那一个进程。
    """
    marks: dict[str, int] = {}
    spawn: int | None = None
    iec_warm = False
    for line in hdc("hilog -x 2>/dev/null").splitlines():
        found = LINE.match(line)
        if not found or found.group(2) != pid:
            continue
        at = ms_of(found.group(1))
        if at < since:
            continue
        if spawn is None or at < spawn:
            spawn = at
        for name in MARKERS:
            if name in line and name not in marks:
                marks[name] = at
        if "iec:done" in line:
            iec_warm = "warm=true" in line
    return marks, spawn, iec_warm


LOCKED = "10106102"


def assert_unlocked(start_output: str) -> None:
    """锁屏时 `aa start` 会返回 10106102，测出来的全是空数据。"""
    if LOCKED in start_output or "screen is locked" in start_output.lower():
        raise SystemExit(
            "设备锁屏了：`aa start` 被拒（10106102）。解锁屏幕后再测——"
            "这个限制下无法自动完成，设备不会自动解除密码锁。"
        )


def one_run(index: int) -> dict[str, int | bool | str] | None:
    hdc(f"sh -c 'aa force-stop {BUNDLE}'")
    time.sleep(2.0)
    # 时间窗起点比 `aa start` 略早，避免把 appspawn 的第一行挡掉。
    since = ms_of(hdc("date +%H:%M:%S.%3N").strip()) - 300
    assert_unlocked(hdc(f"sh -c 'aa start -b {BUNDLE} -a {ABILITY}'"))
    time.sleep(WAIT_SECS)

    pids = hdc(f"pidof {BUNDLE}").strip().split()
    if not pids:
        print(f"run {index:>2}: 进程没起来")
        return None
    marks, spawn, iec_warm = collect(pids[0], since)
    if not marks:
        print(f"run {index:>2}: 没有打点（打点是否已加回并重新构建？）")
        return None
    base = marks.get("ability:onCreate")
    first_paint = marks.get("web:firstContentfulPaint")
    if base is None or first_paint is None:
        print(f"run {index:>2}: 打点不全，缺 {[m for m in ('ability:onCreate', 'web:firstContentfulPaint') if m not in marks]}")
        return None

    row: dict[str, int | bool | str] = {"iec_warm": iec_warm}
    for name in MARKERS:
        if name in marks:
            row[name] = marks[name] - base
    if spawn is not None:
        row["spawn"] = base - spawn
    return row


def stat(rows: list[dict], key: str) -> str:
    values = sorted(int(r[key]) for r in rows if key in r)
    if not values:
        return "—"
    p50 = statistics.median(values)
    p90 = values[max(0, min(len(values) - 1, round(len(values) * 0.9) - 1))]
    return f"{p50:>6.0f} {p90:>6.0f} {values[0]:>6.0f} {values[-1]:>6.0f}"


def main() -> int:
    runs = int(sys.argv[1]) if len(sys.argv) > 1 else 10
    if len(sys.argv) > 2:
        DEVICE.append(sys.argv[2])

    if not hdc(f"pidof {BUNDLE}").strip():
        assert_unlocked(hdc(f"sh -c 'aa start -b {BUNDLE} -a {ABILITY}'"))
        time.sleep(3.0)
        if not hdc(f"pidof {BUNDLE}").strip():
            print("应用没起来：先确认已安装。")
            return 1

    rows = [row for row in (one_run(i + 1) for i in range(runs)) if row]
    if not rows:
        print("\n没有采到任何数据。")
        return 1

    base_rows = [r for r in rows if "spawn" in r]
    print(f"\n=== n={len(rows)} ===")
    print(f"{'区间':<26}{'p50':>6}{'p90':>7}{'min':>7}{'max':>7}   (ms)")
    print(f"{'进程创建 → ability:onCreate':<26}{stat(base_rows, 'spawn')}")
    for name in MARKERS[1:]:
        print(f"{'onCreate → ' + name:<26}{stat(rows, name)}")
    print(f"{'onCreate → 首次内容绘制':<26}{stat(rows, 'web:firstContentfulPaint')}")
    if base_rows:
        for row in base_rows:
            row["spawn_to_fcp"] = int(row["spawn"]) + int(row["web:firstContentfulPaint"])
        print(f"{'进程创建 → 首次内容绘制':<26}{stat(base_rows, 'spawn_to_fcp')}")

    cold = [r for r in rows if not r["iec_warm"]]
    if cold:
        print(f"\nIEC 未预热 {len(cold)} 次（首次安装后）：首次内容绘制 "
              f"p50={statistics.median(int(r['web:firstContentfulPaint']) for r in cold):.0f} ms")
    return 0


if __name__ == "__main__":
    sys.exit(main())
