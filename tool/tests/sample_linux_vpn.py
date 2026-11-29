#!/usr/bin/env python3
"""Record CPU, RSS and live core count while GhostBox stays in one mode."""
import argparse
import json
import os
from pathlib import Path
import time


def snapshot(app_pid):
    rows = {}
    for entry in Path("/proc").iterdir():
        if not entry.name.isdecimal():
            continue
        try:
            stat = (entry / "stat").read_text()
            command, fields = stat[stat.index("(") + 1:].rsplit(")", 1)
            fields = fields.split()
            if fields[0] != "Z":
                rows[int(entry.name)] = (
                    command, int(fields[1]), int(fields[11]) + int(fields[12]),
                    int(fields[19]), int(fields[21]) * os.sysconf("SC_PAGE_SIZE"),
                )
        except (OSError, ValueError, IndexError):
            continue

    if app_pid not in rows:
        raise SystemExit(f"GhostBox PID {app_pid} is unavailable")
    descendants = {app_pid}
    while True:
        children = {
            pid for pid, row in rows.items() if row[1] in descendants
        } - descendants
        if not children:
            break
        descendants.update(children)
    return {
        pid: rows[pid] for pid in descendants
        if pid == app_pid or rows[pid][0] in {"xray", "sing-box"}
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("pid", type=int)
    parser.add_argument("mode", choices=["foreground", "background", "idle"])
    parser.add_argument("--seconds", type=int, default=30)
    args = parser.parse_args()
    if args.seconds < 1:
        parser.error("--seconds must be positive")
    ticks_per_second = os.sysconf("SC_CLK_TCK")
    previous = snapshot(args.pid)
    start = previous_time = time.monotonic()
    for sample in range(1, args.seconds + 1):
        time.sleep(max(0, start + sample - time.monotonic()))
        current = snapshot(args.pid)
        now = time.monotonic()
        stable = {pid for pid in current.keys() & previous.keys()
                  if current[pid][3] == previous[pid][3]}
        cpu = sum(current[pid][2] - previous[pid][2] for pid in stable)
        print(json.dumps({
            "mode": args.mode,
            "elapsed_s": round(now - start, 3),
            "cpu_percent_one_logical_cpu": round(
                100 * cpu / ticks_per_second / (now - previous_time), 3),
            "app_rss_bytes": current[args.pid][4],
            "core_rss_bytes": sum(row[4] for pid, row in current.items()
                                  if pid != args.pid),
            "core_count": len(current) - 1,
            "process_set_stable": len(stable) == len(current) == len(previous),
        }), flush=True)
        previous, previous_time = current, now


if __name__ == "__main__":
    main()
