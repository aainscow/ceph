#!/usr/bin/env python3
"""Pool migration helpers of the kernel-vm migration tests (host side).

kvt_mig.py state <pool>
    Shell assignments for the pool named <pool>: mig_state (none,
    migrating, done or gone), mig_id (that pool's id), mig_src (its
    source's id, -1 if none), mig_pgs (the source's migrating PGs, hex
    seeds), mig_lowest (the source's lowest_migrated_pg), mig_flags and
    mig_src_flags (flag names), mig_pg_num, mig_pgp_num, mig_resend
    (last_force_op_resend_prenautilus) and mig_epoch.
kvt_mig.py pulse <pool> <fraction> [pulses]
    With norecover set (recovery moves the objects of a migration), let
    recovery run in short pulses until a migrating PG has moved <fraction>
    of its objects and has more to move.  Leaves norecover set.  Exit 0
    when there, 3 if no PG is migrating any more, 1 if it never got there.
kvt_mig.py held <name part> [seconds]
    The client requests on objects whose name holds <name part> that an
    OSD has kept waiting for <seconds> (default 5) or more, one line each.
    Exit 0 if there is one, 1 if none.
kvt_mig.py snap <file> <client gid> <object prefix>
    Add the client's ops on objects with that prefix that the OSDs' op
    histories hold now to <file>.  The histories are bounded, and a
    migration's own ops push a test's out, so a test takes one after each
    phase.
kvt_mig.py ops <file> <source id>
    Those ops counted by where they went and by what the map they were sent
    with said of their source PG; shell assignments ops_<class>_<kind> and
    others (see cmd_ops()).
kvt_mig.py full <console> <target id> <object prefix> <objects> <grace>
    The writes of guest/mig-full.cmd while its kernel's map marked the
    target pool full; shell assignments full_*.
kvt_mig.py notify <pool> <object> [timeout ms]
    An rbd header update notify to the object's watchers: prints
    "NOTIFY rc=<r> acks=<gids> timeouts=<gids>".
kvt_mig.py writer <pool> <image> <first object> <objects> <stop file> [pause]
    librbd writes and checks 64 KiB at offset 8 KiB of those objects, round
    after round until the stop file exists; exit 1 on any failure.
"""
import json
import os
import re
import struct
import subprocess
import sys
import threading
import time
from collections import defaultdict


def log(msg):
    print("kvt_mig: " + msg, file=sys.stderr, flush=True)


def ceph(*args):
    return subprocess.check_output(("ceph",) + args, text=True)


def ceph_json(*args):
    return json.loads(ceph(*(args + ("--format=json",))))


def osd_dump(epoch=None):
    if epoch is None:
        return ceph_json("osd", "dump")
    return ceph_json("osd", "dump", str(epoch))


def seeds(pgs):
    """The seeds of a pool's migrating_pgs as dumped: "5.f,5.e", or a list
    of pgids, as the release has it."""
    if not isinstance(pgs, str):
        pgs = " ".join(str(p) for p in pgs or [])
    return {int(s, 16) for s in re.findall(r"\d+\.([0-9a-f]+)", pgs)}


def migration(dump, name):
    """(state, pool, source pool) of the pool named name."""
    pools = dump["pools"]
    tip = next((p for p in pools if p["pool_name"] == name), None)
    if tip is None:
        return "gone", None, None
    if "migration_src" in tip:
        src = next((p for p in pools if p["pool"] == tip["migration_src"]),
                   None)
        return "migrating", tip, src
    srcs = [p for p in pools if p.get("migration_target") == tip["pool"]]
    if srcs:
        return "done", tip, max(srcs, key=lambda p: p["pool"])
    return "none", tip, None


def cmd_state(name):
    d = osd_dump()
    st, tip, src = migration(d, name)
    tip = tip or {}
    src = src or {}
    pgs = sorted(seeds(src.get("migrating_pgs")), reverse=True)
    print("mig_state=%s mig_id=%s mig_src=%s mig_pgs=%s mig_lowest=%s "
          "mig_flags=%s mig_src_flags=%s mig_pg_num=%s mig_pgp_num=%s "
          "mig_resend=%s mig_epoch=%s" % (
              st, tip.get("pool", -1), src.get("pool", -1),
              ",".join("%x" % s for s in pgs),
              src.get("lowest_migrated_pg", 0),
              tip.get("flags_names", "") or "-",
              src.get("flags_names", "") or "-",
              tip.get("pg_num", 0), tip.get("pg_placement_num", 0),
              tip.get("last_force_op_resend_prenautilus", 0), d["epoch"]))


def progress(name):
    """(moved, left) objects of the migrating PG that is furthest along of
    those with objects left (of all the migrating PGs if none has any left),
    or None.  PGs move one after another, and one that is done leaves the
    set, so the sum over the set says little of how far a PG is."""
    st, _, src = migration(osd_dump(), name)
    if st != "migrating" or not src:
        return None
    want = seeds(src.get("migrating_pgs"))
    if not want:
        return None
    j = ceph_json("pg", "ls-by-pool", src["pool_name"])
    stats = j["pg_stats"] if isinstance(j, dict) else j
    moved = left = 0
    best = None
    for s in stats:
        if int(s["pgid"].split(".")[1], 16) in want:
            m = s["stat_sum"].get("num_objects_migrated", 0)
            n = s["stat_sum"].get("num_objects", 0)
            moved += m
            left += n
            if n and (best is None or m * sum(best) > best[0] * (m + n)):
                best = (m, n)
    return best or (moved, left)


def settled_progress(name):
    """progress() once the OSDs' reports stop changing it (stats lag)."""
    last = None
    for _ in range(12):
        p = progress(name)
        if p is None or p == last:
            return p
        last = p
        time.sleep(6)
    return last


def cmd_pulse(name, fraction, pulses):
    secs = 1.0
    last_moved = 0
    for i in range(pulses + 1):
        p = settled_progress(name)
        if p is None:
            log("pulse: no PG is migrating any more")
            return 3
        moved, left = p
        frac = moved / (moved + left) if moved + left else 1.0
        log("pulse %d: the PG furthest along has moved %d objects, %d left (%.0f%%)"
            % (i, moved, left, 100 * frac))
        if frac >= fraction:
            return 0
        if i == pulses:
            break
        # fewer moved than before: another PG's turn, not a stall
        if i and 0 <= moved - last_moved < 0.02 * (moved + left):
            secs = min(secs * 2, 16)
        last_moved = moved
        ceph("osd", "unset", "norecover")
        time.sleep(secs)
        ceph("osd", "set", "norecover")
        time.sleep(6)
    return 1


# osd_op(client.4123.0:12 5.3s1 5:c8...:::rbd_data.ab.0000000000000001:head
#   [read 12288~4096] snapc 0=[] RETRY=1 ondisk+read+balance_reads+... e45)
DESC = re.compile(r"^osd_op\(client\.(\d+)\.\d+:(\d+) (\d+)\.([0-9a-f]+)"
                  r"(?:s\d+)? (\S+) (\[.*\]) snapc \S+(?: RETRY=\d+)? "
                  r"(\S+) e(\d+)\)")
CLASSES = ("before", "waiting", "migrating", "migrated", "done", "target",
           "unknown")
KINDS = ("direct", "split", "replica", "primary", "write")


def cmd_held(part, age):
    n = 0
    for osd in ceph("osd", "ls").split():
        try:
            ops = json.loads(ceph("tell", "osd." + osd, "dump_ops_in_flight"))
        except (subprocess.CalledProcessError, ValueError):
            log("no ops in flight from osd.%s" % osd)
            continue
        for op in ops.get("ops", []):
            # a request that the PG has put aside says why as its flag
            # point ("waiting for degraded object"; "delayed" before that)
            why = op.get("type_data", {}).get("flag_point", "")
            m = DESC.match(op.get("description", ""))
            if (m and part in m.group(5) and op.get("age", 0) >= age
                    and (why == "delayed" or why.startswith("waiting for "))
                    and why != "waiting for sub ops"):
                print("osd.%s has kept client.%s's %s on %s (PG %s.%s) waiting for %.0fs: %s"
                      % (osd, m.group(1), m.group(6), m.group(5).split(":")[-2],
                         m.group(3), m.group(4), op["age"], why))
                n += 1
    return 0 if n else 1


def object_of(hobj, prefix):
    m = re.search(r":(" + re.escape(prefix) + r"[^:]*):", hobj)
    return m.group(1) if m else None


def cmd_snap(path, gid, prefix):
    n = 0
    with open(path, "a") as out:
        for osd in ceph("osd", "ls").split():
            try:
                hist = json.loads(ceph("tell", "osd." + osd,
                                       "dump_historic_ops"))
            except (subprocess.CalledProcessError, ValueError):
                log("no op history from osd.%s" % osd)
                continue
            for op in hist.get("ops", []):
                d = op.get("description", "")
                m = DESC.match(d)
                if m and int(m.group(1)) == gid and object_of(m.group(5), prefix):
                    # a shard bounces a read it cannot serve yet before
                    # starting on it (see kvt_osd_ops in lib.sh)
                    ev = [e.get("event") for e in
                          op.get("type_data", {}).get("events", [])]
                    out.write("%s\t%s\t%s\t%s\n" % (
                        osd, op.get("initiated_at"),
                        "served" if "started" in ev else "bounced", d))
                    n += 1
    log("%d ops of client.%d on %s* in the op histories" % (n, gid, prefix))


def cmd_ops(path, src_id):
    maps = {}
    primaries = {}
    names = {p["pool"]: p["pool_name"] for p in osd_dump()["pools"]}
    with open(path) as f:
        ops = sorted(set(tuple(l.rstrip("\n").split("\t", 3)) for l in f))

    def window(epoch, seed):
        """What the map the op was sent with said of its source PG."""
        if epoch not in maps:
            try:
                maps[epoch] = {p["pool"]: p for p in osd_dump(epoch)["pools"]}
            except subprocess.CalledProcessError:
                maps[epoch] = None
        if maps[epoch] is None:
            return "unknown"
        p = maps[epoch].get(src_id)
        if p is None or "migration_target" not in p:
            return "before"
        pgs = seeds(p.get("migrating_pgs"))
        if seed in pgs:
            return "migrating"
        low = p.get("lowest_migrated_pg", 0)
        if not pgs and not low:
            return "done"
        return "migrated" if seed >= low else "waiting"

    def off_primary(osd, pool, seed, obj):
        """Whether osd is not the PG's acting primary (False if unknown)."""
        if (pool, seed) not in primaries:
            try:
                m = ceph_json("osd", "map", names[pool], obj)
                primaries[pool, seed] = m["acting_primary"]
            except (subprocess.CalledProcessError, KeyError):
                log("no primary for %d.%x" % (pool, seed))
                primaries[pool, seed] = None
        prim = primaries[pool, seed]
        return prim is not None and int(osd) != prim

    count = defaultdict(int)
    split_osds = defaultdict(set)
    ops_of_tid = defaultdict(list)
    total = 0
    for osd, _, served, desc in ops:
        m = DESC.match(desc)
        tid, pool, seed = int(m.group(2)), int(m.group(3)), int(m.group(4), 16)
        hobj, opstr, flags, epoch = m.group(5, 6, 7, 8)
        obj = hobj.split(":")[4] if hobj.count(":") >= 5 else hobj
        flags = set(flags.split("+"))
        total += 1
        cls = window(int(epoch), seed) if pool == src_id else "target"
        nonprim = off_primary(osd, pool, seed, obj)
        if "write" in flags:
            kind = "write"
        elif "ec_direct_read" in flags:
            kind = "split" if "get-internal-versions" in opstr else "direct"
            if pool != src_id:
                count["target_ecdirect"] += 1
        elif nonprim:
            kind = "replica"
        else:
            kind = "primary"
        count[cls, kind] += 1
        if kind != "write" and nonprim:
            count[cls, "nonprimary"] += 1
            if served == "served":
                count[cls, "served"] += 1
        if kind == "split" and served == "served":
            split_osds[cls, obj].add(osd)
        ops_of_tid[tid].append((pool, osd, kind, flags, seed, obj))
    for (cls, obj), osds in split_osds.items():
        if len(osds) > 1:
            count[cls, "splitobjs"] += 1
    # A request that went to the source and then to another pool kept its
    # tid.  A single-chunk direct read sent on so must have gone as a plain
    # read to the primary there (balance and direct read flags cleared).
    redirected = 0
    for recs in ops_of_tid.values():
        if not any(r[0] == src_id for r in recs) or \
           all(r[0] == src_id for r in recs):
            continue
        redirected += 1
        if any(r[0] == src_id and r[2] == "direct" for r in recs):
            count["redir_direct"] += 1
            if any(r[0] != src_id and
                   ({"ec_direct_read", "balance_reads"} & r[3] or
                    off_primary(r[1], r[0], r[4], r[5])) for r in recs):
                count["redir_direct_bad"] += 1

    # nonprimary: reads on an OSD other than the PG's primary, served: of
    # those, the ones the OSD started on, splitobjs: objects whose split
    # reads more than one OSD served
    cols = KINDS + ("nonprimary", "served", "splitobjs")
    log("%d ops, by the source PG's state in the map each was sent with "
        "(target: ops on another pool)" % total)
    log("%-10s" % "" + "".join("%11s" % k for k in cols))
    for cls in CLASSES:
        row = [count[cls, k] for k in cols]
        if any(row):
            log("%-10s" % cls + "".join("%11d" % n for n in row))
    log("requests seen on the source and on another pool (redirected or "
        "resent): %d, of them single-chunk direct reads: %d, which did not "
        "go as plain reads to the primary there: %d; EC direct reads on "
        "another pool: %d" % (redirected, count["redir_direct"],
                              count["redir_direct_bad"],
                              count["target_ecdirect"]))
    out = ["ops_total=%d" % total, "ops_redirected=%d" % redirected,
           "ops_redir_direct=%d" % count["redir_direct"],
           "ops_redir_direct_bad=%d" % count["redir_direct_bad"],
           "ops_target_ecdirect=%d" % count["target_ecdirect"]]
    for cls in CLASSES:
        for k in cols:
            out.append("ops_%s_%s=%d" % (cls, k, count[cls, k]))
    print(" ".join(out))


W_LINE = re.compile(r"MF-W (\d+) (\d+) (OK|ERR|BAD) uptime=([\d.]+) ?(.*)")
FULL_LINE = re.compile(r"MF-FULL uptime=([\d.]+) pools ?(.*)")
PAUSED_LINE = re.compile(r"MF-PAUSED uptime=([\d.]+) (.*)")
KLOG = re.compile(r"\[ *\d+\.\d{6}\]")
END_SLACK = 2.0


def cmd_full(console, tgt, prefix, nobjs, grace):
    t_full = t_free = None
    writes, paused = [], []
    with open(console, errors="replace") as f:
        for line in f:
            line = line.rstrip("\n")
            m = FULL_LINE.search(line)
            if m:
                t, ids = float(m.group(1)), m.group(2).split()
                if t_full is None and str(tgt) in ids:
                    t_full = t
                elif t_full is not None and t_free is None and str(tgt) not in ids:
                    t_free = t
                continue
            m = W_LINE.search(line)
            if m:
                writes.append((int(m.group(1)), m.group(3), float(m.group(4)),
                               m.group(5)))
                continue
            m = PAUSED_LINE.search(line)
            if m:
                paused.append((float(m.group(1)), m.group(2).split("\t")))
    out = {"seen": int(t_full is not None), "freed": int(t_free is not None)}
    if t_full is None:
        print(" ".join("full_%s=%d" % kv for kv in out.items()))
        return
    start, end = t_full + grace, t_free if t_free is not None else float("inf")
    # The guest looks at its map twice a second: a write let go by the map
    # that lifted the quota can end before the guest says the pool is free.
    end_in = end - END_SLACK
    ok_in, err_in, resumed = set(), set(), set()
    errs = err_other = cut = bad = 0
    for obj, res, t, msg in writes:
        if res == "BAD":
            bad += 1
        elif res == "ERR":
            errs += 1
            if "No space left" in msg:
                pass
            elif KLOG.search(msg):
                cut += 1    # a kernel message cut the line short
            else:
                err_other += 1
        if start < t < end_in:
            (ok_in if res == "OK" else err_in).add(obj)
        elif t >= end_in and res == "OK":
            resumed.add(obj)
    names = {"%s.%016x" % (prefix, i): i for i in range(nobjs)}
    paused_tgt = paused_other = 0
    paused_objs = set()
    attempts = defaultdict(set)
    for t, fields in paused:
        if t < t_full or t > end or len(fields) < 11:
            continue
        if fields[2].split(".")[0] == str(tgt):
            paused_tgt += 1
        else:
            paused_other += 1
        if fields[7] in names:
            paused_objs.add(names[fields[7]])
        # tid, and attempts: the third field from the end
        attempts[fields[0]].add(fields[-3])
    resent = sum(1 for a in attempts.values() if len(a) > 1)
    out.update(window=int(end - start) if t_free is not None else -1,
               objs_ok_in=len(ok_in), objs_err_in=len(err_in),
               objs_mixed=len(ok_in & err_in),
               objs_held=nobjs - len(ok_in | err_in),
               objs_resumed=len(resumed), errs=errs, err_other=err_other,
               bad=bad, paused_tgt=paused_tgt, paused_other=paused_other,
               paused_resent=resent, objs_paused=len(paused_objs),
               objs_paused_ok=len(paused_objs & ok_in))
    log("target full in the guest's map from uptime %.1f to %s; past a grace "
        "of %ds, objects with writes that ended well: %s, that failed: %s; "
        "objects with requests held: %s"
        % (t_full, "%.1f" % t_free if t_free is not None else "the end", grace,
           sorted(ok_in), sorted(err_in), sorted(paused_objs)))
    if cut:
        log("%d failed writes whose error a kernel message cut short" % cut)
    print(" ".join("full_%s=%d" % kv for kv in out.items()))


def connect():
    import rados
    cluster = rados.Rados(conffile="")
    cluster.conf_parse_env()
    cluster.connect(timeout=60)
    return cluster


def cmd_notify(pool, obj, timeout):
    cluster = connect()
    ioctx = cluster.open_ioctx(pool)
    done = threading.Event()
    res = {}

    def cb(comp, r, acks, timeouts):
        res.update(r=r, acks=acks, timeouts=timeouts)
        done.set()

    # librbd's NotifyMessage: ENCODE_START(1, 1), u32 notify_op 3
    # (HEADER_UPDATE); the kernel acks only what it can decode.  The binding
    # takes a str; every byte is < 0x80, so it goes out unchanged.
    payload = struct.pack("<BBII", 1, 1, 4, 3).decode("latin-1")
    ioctx.aio_notify(obj, cb, msg=payload, timeout_ms=timeout)
    done.wait(timeout / 1000 + 30)

    def ids(lst):
        return ",".join(str(a[0]) for a in (lst or [])) or "-"
    print("NOTIFY rc=%s acks=%s timeouts=%s" % (res.get("r"), ids(res.get("acks")),
                                                ids(res.get("timeouts"))),
          flush=True)
    ioctx.close()
    cluster.shutdown()


def cmd_writer(pool, image, first, n, stop, pause=0.5):
    import rbd
    blk, off, objsize = 65536, 8192, 4 << 20
    cluster = connect()
    ioctx = cluster.open_ioctx(pool)
    img = rbd.Image(ioctx, image)
    rounds = fails = errors = 0
    while not os.path.exists(stop):
        try:
            data = {}
            for i in range(first, first + n):
                data[i] = os.urandom(blk)
                img.write(data[i], i * objsize + off)
            for i in range(first, first + n):
                if img.read(i * objsize + off, blk) != data[i]:
                    fails += 1
            rounds += 1
        except Exception as e:
            errors += 1
            print("WRITER error %s" % e, flush=True)
        time.sleep(pause)
    img.close()
    ioctx.close()
    cluster.shutdown()
    print("WRITER rounds=%d verify_fail=%d errors=%d" % (rounds, fails, errors),
          flush=True)
    return 0 if rounds and not fails and not errors else 1


def main(argv):
    cmd, args = argv[1], argv[2:]
    if cmd == "state":
        cmd_state(args[0])
    elif cmd == "pulse":
        return cmd_pulse(args[0], float(args[1]),
                         int(args[2]) if len(args) > 2 else 20)
    elif cmd == "held":
        return cmd_held(args[0], float(args[1]) if len(args) > 1 else 5)
    elif cmd == "snap":
        cmd_snap(args[0], int(args[1]), args[2])
    elif cmd == "ops":
        cmd_ops(args[0], int(args[1]))
    elif cmd == "full":
        cmd_full(args[0], int(args[1]), args[2], int(args[3]), float(args[4]))
    elif cmd == "notify":
        cmd_notify(args[0], args[1], int(args[2]) if len(args) > 2 else 10000)
    elif cmd == "writer":
        return cmd_writer(args[0], args[1], int(args[2]), int(args[3]), args[4],
                          float(args[5]) if len(args) > 5 else 0.5)
    else:
        sys.exit("kvt_mig.py: unknown command " + cmd)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
