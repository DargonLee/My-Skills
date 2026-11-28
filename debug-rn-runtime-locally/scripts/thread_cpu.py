#!/usr/bin/env python3
"""采样鸿蒙 App 进程里每个线程的 CPU 占用，回答「进页 / 点击时是主线程忙还是 JS 线程忙」。

读设备上的 /proc/<pid>/task/<tid>/stat，utime / stime 的单位是 10ms 节拍（CLK_TCK=100），
所以 CPU% = 增量节拍 x 10 / 间隔毫秒 x 100。JS 线程按线程名 RNOH_JS 识别。

用法：
  python3 thread_cpu.py                      # 采样当前 App 进程 10 秒，每秒一轮
  python3 thread_cpu.py --duration 30 --interval 0.5
  python3 thread_cpu.py --pid 23015 --top 8 --names RNOH_JS,mqtid
"""
import argparse
import os
import shutil
import subprocess
import sys

DEFAULT_HDC = "/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/toolchains/hdc"
DEFAULT_BUNDLE = "cn.ninebot.ninebot.hm"
TICK_MS = 10
STATES = set("RSDZTtWXxKPI")

DEVICE_SCRIPT = r"""
PID=__PID__; N=__COUNT__; i=0
while [ "$i" -le "$N" ]; do
  echo "S $(date +%s%3N)"
  L=$(ls /proc/$PID/task)
  echo "$L" | sed "s@^@/proc/$PID/task/@; s@\$@/stat@" | xargs cat 2>/dev/null | sed 's/^\([0-9][0-9]*\) .*) /\1 /' | sed 's/^/T /'
  echo "$L" | sed "s@^@/proc/$PID/task/@; s@\$@/comm@" | xargs cat 2>/dev/null | sed 's/^/N /'
  i=$((i+1)); [ "$i" -le "$N" ] && sleep __SLEEP__
done
"""


def find_hdc():
    candidates = [os.environ.get("HDC"), DEFAULT_HDC, shutil.which("hdc")]
    for candidate in candidates:
        if candidate and os.path.exists(candidate):
            return candidate
    sys.exit("找不到 hdc，可用环境变量 HDC 指定路径")


def resolve_pid(hdc, bundle, explicit):
    if explicit:
        return explicit
    output = subprocess.run([hdc, "shell", f"pidof {bundle}"], capture_output=True, text=True)
    pids = output.stdout.split()
    if not pids:
        sys.exit(f"设备上没有 {bundle} 的进程，先把 App 打开")
    return int(pids[0])


def parse(text):
    samples = []
    current = None
    for raw in text.splitlines():
        line = raw.rstrip("\r")
        if line.startswith("S "):
            current = {"ts": int(line.split()[1]), "ticks": {}, "names": []}
            samples.append(current)
        elif current is None:
            continue
        elif line.startswith("T "):
            parts = line.split()
            if len(parts) < 15 or parts[2] not in STATES:
                continue
            current["ticks"][int(parts[1])] = (int(parts[13]), int(parts[14]))
        elif line.startswith("N "):
            current["names"].append(line[2:])
    names = {}
    for sample in samples:
        tids = list(sample["ticks"])
        if len(sample["names"]) == len(tids):
            for tid, name in zip(tids, sample["names"]):
                names[tid] = name
        sample["names"] = dict(names)
    return samples


def label(tid, names, pid):
    name = names.get(tid, "?")
    return f"{name}{' (主线程)' if tid == pid else ''}"


def main():
    parser = argparse.ArgumentParser(description="按线程采样鸿蒙 App 进程的 CPU 占用")
    parser.add_argument("--pid", type=int, help="进程 pid，默认按 bundle 名查")
    parser.add_argument("--bundle", default=DEFAULT_BUNDLE)
    parser.add_argument("--interval", type=float, default=1.0, help="两轮之间的等待秒数，默认 1")
    parser.add_argument("--duration", type=float, default=10.0, help="采样总时长秒数，默认 10")
    parser.add_argument("--top", type=int, default=5, help="每轮和汇总里列出前几名，默认 5")
    parser.add_argument("--names", default="RNOH_JS", help="始终列出的线程名，逗号分隔")
    args = parser.parse_args()

    hdc = find_hdc()
    pid = resolve_pid(hdc, args.bundle, args.pid)
    count = max(1, int(args.duration / max(args.interval, 0.2)))
    script = (
        DEVICE_SCRIPT.replace("__PID__", str(pid))
        .replace("__COUNT__", str(count))
        .replace("__SLEEP__", str(args.interval))
    )
    run = subprocess.run([hdc, "shell", script], capture_output=True, text=True)
    samples = parse(run.stdout)
    if len(samples) < 2:
        sys.exit(f"没取到足够样本（{len(samples)} 轮）：{run.stderr.strip()[:200]}")

    watch = {name.strip() for name in args.names.split(",") if name.strip()}
    start = samples[0]["ts"]
    total = {}
    print(f"pid={pid}  轮数={len(samples)}  线程数={len(samples[0]['ticks'])}")
    for index in range(1, len(samples)):
        previous, sample = samples[index - 1], samples[index]
        span = sample["ts"] - previous["ts"]
        if span <= 0:
            continue
        busy = {}
        for tid, (utime, stime) in sample["ticks"].items():
            before = previous["ticks"].get(tid)
            if before:
                busy[tid] = (utime - before[0]) + (stime - before[1])
        for tid, ticks in busy.items():
            total[tid] = total.get(tid, 0) + ticks
        ranked = sorted(busy.items(), key=lambda item: item[1], reverse=True)
        shown = {tid for tid, _ in ranked[: args.top]}
        shown.add(pid)
        shown.update(tid for tid in busy if sample["names"].get(tid) in watch)
        rows = sorted(shown, key=lambda tid: busy[tid], reverse=True)
        sum_pct = sum(ticks for ticks in busy.values()) * TICK_MS / span * 100
        print(f"[+{(sample['ts'] - start) / 1000:.1f}s] 线程合计 {sum_pct:.0f}%（多核，可超过 100%）")
        for tid in rows:
            print(f"    {label(tid, sample['names'], pid):<28} {busy[tid] * TICK_MS / span * 100:6.1f}%")

    span = samples[-1]["ts"] - start
    if span <= 0:
        return
    ranked = sorted(total.items(), key=lambda item: item[1], reverse=True)
    shown = [tid for tid, _ in ranked[: args.top]]
    if pid not in shown and pid in total:
        shown.append(pid)
    shown.extend(tid for tid in total if samples[-1]["names"].get(tid) in watch and tid not in shown)
    print(f"汇总 {span / 1000:.1f}s：")
    for tid in shown:
        print(f"    {label(tid, samples[-1]['names'], pid):<28} 忙 {total[tid] * TICK_MS / 1000:.2f}s（{total[tid] * TICK_MS / span * 100:.0f}%）")


if __name__ == "__main__":
    main()
