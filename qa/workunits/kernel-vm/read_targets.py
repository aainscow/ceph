#!/usr/bin/env python3
"""What the monitors and OSDs say about objects and requests, for the
t_read_*.sh kernel-vm tests.  Only the ceph CLI is used.

read_targets.py ops <gid> <object regex>
    The ops of client.<gid> on objects whose name matches, as the OSDs that
    are up remember them (dump_historic_ops), one per line:
    "<osd> <tid> <object> <pgid> <retry> <flags> <ops>", blanks in <ops>
    as "_".  <pgid> carries the shard of an EC op ("5.3s1").
read_targets.py objects <pool> <prefix> <first> <last>
    For the RBD data objects <first>..<last> of an image:
    "<n> <pgid> <primary> <acting>"; <acting> comma separated, -1 for a
    shard without an OSD.
read_targets.py pool <pool> <key>...
    The values of the pool's keys in "ceph osd dump", one per line.
read_targets.py epoch
    The current osdmap epoch.
read_targets.py when <epoch> <expression>
    The first osdmap epoch after <epoch> for which the python expression is
    true.  It sees dump (that epoch's "ceph osd dump"), pool(name or id)
    and osd(id), the entries of dump.
read_targets.py tree
    "<osd> <host> <datacenter>" for each OSD in CRUSH ("-": none).
read_targets.py judge <watch answer> <tid> <epoch> <want> [<osd>]
    What request <tid> did when the osdmap changed at <epoch>, from the
    histories of read-ctl.cmd's watch.  <want>: stay (not sent again),
    resend (sent again: ended, moved, or more attempts), same (sent again
    to the same OSD), gone (ended), primary (moved to <osd> without the
    balance, localize and EC direct read flags).  Before <epoch> the request
    may only have been sent again to its OSD by a session reset.  Prints
    what it saw; exits 0 if the request did what was wanted, 1 if not, 2 if
    the history cannot tell (the request changed otherwise before <epoch>,
    or only its attempts tell and the kernel reset its OSD session).
"""

import json
import re
import subprocess
import sys

CRUSH_ITEM_NONE = 2147483647
# CEPH_OSD_FLAG_BALANCE_READS, _LOCALIZE_READS, _EC_DIRECT_READ
REPLICA_FLAGS = 0x100 | 0x2000 | 0x10000000

# MOSDOp::print(): reqid, pgid, hobject, ops, snapc, [RETRY], flags, epoch
DESC = re.compile(r"^osd_op\(client\.(\d+)\.\d+:(\d+) (\S+) (\S+) (.*) "
                  r"snapc \S+(?: RETRY=(\d+))? (\S+) e\d+\)$")


def ceph(*args, timeout=120):
    return subprocess.run(("ceph",) + args, check=True, text=True,
                          capture_output=True, timeout=timeout).stdout


def ceph_json(*args, timeout=120):
    return json.loads(ceph(*args, "-f", "json", timeout=timeout))


def ops(gid, pattern):
    want = re.compile(pattern)
    for osd in [o["osd"] for o in ceph_json("osd", "dump")["osds"] if o["up"]]:
        try:
            hist = json.loads(ceph("tell", "osd.%d" % osd, "dump_historic_ops",
                                   timeout=60))
        except (subprocess.SubprocessError, ValueError) as e:
            print("read_targets: osd.%d: %s" % (osd, e), file=sys.stderr)
            continue
        for op in hist.get("ops", []):
            m = DESC.match(op.get("description", ""))
            if not m or m.group(1) != gid:
                continue
            hobj = m.group(4).split(":")
            name = hobj[4] if len(hobj) > 5 else m.group(4)
            if not want.search(name):
                continue
            print(osd, m.group(2), name, m.group(3), m.group(6) or 0,
                  m.group(7), m.group(5).replace(" ", "_"))


def objects(pool, prefix, first, last):
    for n in range(int(first), int(last) + 1):
        m = ceph_json("osd", "map", pool, "%s.%016x" % (prefix, n))
        acting = ",".join(str(-1 if x == CRUSH_ITEM_NONE else x)
                          for x in m["acting"])
        print(n, m["pgid"], m["acting_primary"], acting)


def find_pool(dump, name):
    for p in dump["pools"]:
        if p["pool_name"] == name or str(p["pool"]) == str(name):
            return p
    raise KeyError("no pool %s in osdmap e%d" % (name, dump["epoch"]))


def find_osd(dump, osd):
    for o in dump["osds"]:
        if o["osd"] == int(osd):
            return o
    raise KeyError("no osd.%s in osdmap e%d" % (osd, dump["epoch"]))


def when(epoch, expr):
    last = ceph_json("osd", "dump")["epoch"]
    for e in range(int(epoch) + 1, last + 1):
        dump = ceph_json("osd", "dump", str(e))
        env = {"dump": dump,
               "pool": lambda name, d=dump: find_pool(d, name),
               "osd": lambda osd, d=dump: find_osd(d, osd)}
        if eval(expr, env):
            print(e)
            return
    sys.exit("read_targets: no osdmap from e%d to e%d has %s" %
             (int(epoch) + 1, last, expr))


def tree():
    nodes = {n["id"]: n for n in ceph_json("osd", "tree")["nodes"]}

    def walk(n, host, dc):
        if n["type"] == "host":
            host = n["name"]
        elif n["type"] == "datacenter":
            dc = n["name"]
        if n["id"] >= 0:
            print(n["id"], host, dc)
        for c in n.get("children", []):
            walk(nodes[c], host, dc)

    for n in nodes.values():
        if n["type"] == "root":
            walk(n, "-", "-")


def judge(answer, tid, epoch, want, osd):
    m = re.search(r"(?:^| )%s=(\S*)@(-?\d+)(?: |$)" % re.escape(tid), answer)
    if not m:
        return 2, "no history of tid %s in '%s'" % (tid, answer)
    states = [(int(h.split("/", 1)[0] or 0), h.split("/", 1)[1])
              for h in m.group(1).split(",") if "/" in h]
    kicks = int(m.group(2))
    seen = "tid %s: %s" % (tid, " -> ".join("e%d %s" % s for s in states))
    if kicks:
        seen += "; %d session reset(s) on its first OSD" % kicks
    if not states or states[0][1] == "gone":
        return 2, seen + ": not in flight when the watch began"
    o0, _, f0, a0 = states[0][1].split(":")
    first = None
    for e, s in states[1:]:
        if e >= int(epoch):
            first = s
            break
        # before the map change only a session reset may send it again
        if s == "gone" or s.split(":")[0] != o0 or s.split(":")[2] != f0:
            return 2, seen + ": changed before the map change at e%s" % epoch
        if not kicks:
            return 2, seen + ": sent again before the map change at e%s" % epoch
        a0 = s.split(":")[3]
    if first is None:
        if want == "stay":
            return 0, seen
        return 1, seen + ": not sent again by e%s" % epoch
    if first == "gone":
        if want in ("gone", "resend"):
            return 0, seen
        return 1, seen + ": ended there"
    o, _, flags, a = first.split(":")
    more = int(a) > int(a0)
    if want == "stay":
        return (2 if kicks else 1), seen
    if want == "gone":
        return 1, seen + ": sent again instead of ending"
    if want == "resend":
        if o != o0:
            return 0, seen
        if more:
            return (2 if kicks else 0), seen
        return 1, seen
    if want == "same":
        if o == o0 and more:
            return (2 if kicks else 0), seen
        return 1, seen
    if want == "primary":
        if o == osd and more and not int(flags, 16) & REPLICA_FLAGS:
            return 0, seen
        return 1, seen + ": not to osd.%s without replica-read flags" % osd
    return 2, "unknown want %s" % want


def main():
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "ops":
        ops(args[0], args[1])
    elif cmd == "objects":
        objects(*args)
    elif cmd == "pool":
        dump = ceph_json("osd", "dump")
        p = find_pool(dump, args[0])
        for k in args[1:]:
            v = p.get(k, "")
            print(json.dumps(v) if isinstance(v, (list, dict)) else v)
    elif cmd == "epoch":
        print(ceph_json("osd", "dump")["epoch"])
    elif cmd == "when":
        when(args[0], args[1])
    elif cmd == "tree":
        tree()
    elif cmd == "judge":
        rc, text = judge(args[0], args[1], args[2], args[3],
                         args[4] if len(args) > 4 else "-")
        print(text)
        sys.exit(rc)
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
