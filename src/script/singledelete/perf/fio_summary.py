#!/usr/bin/env python3
"""Summarise one fio run from its JSON output and its per-second IOPS and
maximum completion latency logs (fio_rbd in common.sh), overall and in
named windows of the run.

usage: fio_summary.py PREFIX [--window NAME:START:END ...]
  PREFIX.json, PREFIX_iops.1.log and PREFIX_clat.1.log; START and END are
  seconds from the start of the run
"""

import argparse
import json
import statistics


def pct(values, p):
    if not values:
        return 0
    v = sorted(values)
    return v[min(len(v) - 1, int(p / 100 * len(v)))]


def load_log(path):
    out = []
    try:
        with open(path) as f:
            for line in f:
                fields = [x.strip() for x in line.split(",")]
                if len(fields) >= 2:
                    out.append((int(fields[0]) / 1000, float(fields[1])))
    except FileNotFoundError:
        pass
    return out


def window(name, iops, clat, start, end):
    i = [v for t, v in iops if start <= t < end]
    c = [v / 1e6 for t, v in clat if start <= t < end]
    if not i:
        return f"{name}: no samples"
    med = statistics.median(i)
    stalls = sum(1 for v in i if v < med / 2)
    return (f"{name}: seconds={len(i)} iops_mean={statistics.mean(i):.0f} "
            f"iops_p5={pct(i, 5):.0f} iops_min={min(i):.0f} stall_seconds={stalls} "
            f"max_clat_ms_p50={pct(c, 50):.1f} max_clat_ms_p99={pct(c, 99):.1f} "
            f"max_clat_ms={max(c) if c else 0:.1f}")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("prefix")
    p.add_argument("--window", action="append", default=[])
    a = p.parse_args()
    j = json.load(open(a.prefix + ".json"))
    job = j["jobs"][0]
    lines = []
    for d in ("write", "read"):
        s = job.get(d, {})
        if not s.get("total_ios"):
            continue
        cl = s.get("clat_ns", {})
        pc = cl.get("percentile", {})

        def q(k):
            return pc.get(k, 0) / 1e6
        lines.append(f"{d}: iops={s['iops']:.0f} bw_kib={s['bw']} clat_ms_mean={cl.get('mean', 0) / 1e6:.2f} "
                     f"p50={q('50.000000'):.2f} p99={q('99.000000'):.2f} p99.9={q('99.900000'):.2f} "
                     f"p99.99={q('99.990000'):.2f} max={cl.get('max', 0) / 1e6:.1f}")
    iops = load_log(a.prefix + "_iops.1.log")
    clat = load_log(a.prefix + "_clat.1.log")
    end = iops[-1][0] + 1 if iops else 0
    lines.append(window("all", iops, clat, 0, end))
    for w in a.window:
        name, start, stop = w.split(":")
        lines.append(window(name, iops, clat, float(start), float(stop)))
    print("\n".join(lines))


if __name__ == "__main__":
    main()
