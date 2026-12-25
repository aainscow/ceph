#!/usr/bin/env python3
"""Where a client's ops on a set of objects went, from the OSDs' op histories.

kvt_ops.py dump <object prefix>
    One line per client op that an OSD that is up remembers on objects whose
    name starts with the prefix: <osd> <client id> <pgid> <object> <epoch>
    <flags> <ops> served|bounced, <ops> being name:offset:length items
    joined with ";" (offset and length 0 for ops without an extent), and
    bounced an op the OSD did not start on (see kvt_osd_ops in lib.sh).
    kvt_keep_op_history must have run first.
kvt_ops.py map <pool> <object>...
    One line per object, from ceph osd map: <object> <pgid> <acting primary>
    <acting set, comma separated, in shard order>.
kvt_ops.py check [options] <ops file> <map file>
    Checks the ops of one client (--client) against a map file of the "map"
    form, with an optional tag as fifth column, and counts them by kind
    (write, read, direct: a direct read of one chunk, direct-np: one of a
    shard that cannot be primary, split: a sub-read of a split read; the
    last three again with -served when the OSD served them) and tag.  Every
    op must have gone where the map says: an EC op to the OSD of the shard
    its pgid names, a write or a read without ec_direct_read to the acting
    primary, a read from a replica to a member of the acting set, a direct
    read of one chunk to that chunk's shard (--k, --chunk, --zone-size).
    --need KIND[:TAG]=N fails unless at least N ops of the kind (on objects
    with the tag) were seen.  Exits 1 on any violation or unmet need.
"""
import argparse
import json
import re
import subprocess
import sys

NONE = 0x7fffffff


def run(*args):
    return subprocess.run(args, check=True, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, text=True).stdout


def parse_desc(desc):
    m = re.match(r'osd_op\((\S+) (\S+) (\S+) \[(.*)\] snapc ', desc)
    e = re.search(r' (\S+) e(\d+)\)$', desc)
    if not m or not e:
        return None
    client = re.match(r'client\.(\d+)\.', m.group(1))
    hobj = m.group(3).split(':')
    if not client or len(hobj) < 6:
        return None
    ops = []
    for op in m.group(4).split(','):
        x = re.match(r'\s*(\S+)(?: (\d+)~(\d+))?', op)
        if x:
            ops.append('%s:%s:%s' % (x.group(1), x.group(2) or 0,
                                     x.group(3) or 0))
    return (client.group(1), m.group(2), hobj[4], e.group(2), e.group(1),
            ';'.join(ops))


def dump(prefix):
    osds = json.loads(run('ceph', 'osd', 'dump', '-f', 'json'))['osds']
    for osd in (o['osd'] for o in osds if o['up']):
        try:
            hist = json.loads(run('timeout', '300', 'ceph', 'tell',
                                  'osd.%d' % osd, 'dump_historic_ops'))
        except (subprocess.CalledProcessError, ValueError):
            print('kvt_ops: no op history from osd.%d' % osd, file=sys.stderr)
            continue
        if len(hist.get('ops', [])) >= hist.get('size', 0) > 0:
            print('kvt_ops: the op history of osd.%d is full (%d ops): it has '
                  'dropped its shortest ops' % (osd, hist['size']),
                  file=sys.stderr)
        for op in hist.get('ops', []):
            p = parse_desc(op.get('description', ''))
            if p and p[2].startswith(prefix):
                ev = [e.get('event') for e in
                      op.get('type_data', {}).get('events', [])]
                print(osd, *p, 'served' if 'started' in ev else 'bounced')


def objmap(pool, objs):
    for obj in objs:
        m = json.loads(run('ceph', 'osd', 'map', pool, obj, '-f', 'json'))
        print(obj, m['pgid'], m['acting_primary'],
              ','.join(str(o) for o in m['acting']))


def check(a):
    objs = {}
    with open(a.map) as f:
        for line in f:
            w = line.split()
            if len(w) >= 4:
                objs[w[0]] = {'pgid': w[1], 'primary': int(w[2]),
                              'acting': [int(x) for x in w[3].split(',')],
                              'tag': w[4] if len(w) > 4 else '-'}
    nonprimary = {int(x) for x in a.nonprimary.split(',') if x}
    counts = {}
    bad = []
    seen = skipped = 0
    with open(a.ops) as f:
        for line in f:
            w = line.split()
            if len(w) != 8 or w[1] != a.client:
                continue
            osd, _, pg, obj, epoch, flags, ops, state = w
            osd, epoch = int(osd), int(epoch)
            o = objs.get(obj)
            if o is None:
                continue
            if epoch < a.min_epoch or (a.max_epoch and epoch > a.max_epoch):
                skipped += 1
                continue
            seen += 1
            fl = flags.split('+')
            write = 'write' in fl
            direct = 'ec_direct_read' in fl
            replica = 'balance_reads' in fl or 'localize_reads' in fl
            oplist = [x.split(':') for x in ops.split(';') if x]
            acting, primary = o['acting'], o['primary']
            what = '%s %s on osd.%d (%s, e%d, %s)' % (
                obj, pg, osd, flags, epoch, ops)
            if pg.split('s')[0] != o['pgid']:
                bad.append('%s: the map has pg %s' % (what, o['pgid']))
            m = re.search(r's(\d+)$', pg)
            shard = int(m.group(1)) if m else None
            if write and direct:
                bad.append('%s: a write with ec_direct_read' % what)
            if direct and a.no_direct:
                bad.append('%s: a direct read on this pool' % what)
            if shard is not None:
                if shard >= len(acting) or acting[shard] != osd:
                    bad.append('%s: shard %d is on osd.%s' % (
                        what, shard,
                        acting[shard] if shard < len(acting) else '-'))
                if (write or not direct) and osd != primary:
                    bad.append('%s: not a direct read, the primary is osd.%d'
                               % (what, primary))
            elif write or not replica:
                if osd != primary:
                    bad.append('%s: the primary is osd.%d' % (what, primary))
            elif osd not in acting:
                bad.append('%s: not in the acting set %s' % (what, acting))
            zs = a.zone_size or len(acting)
            kinds = []
            if write:
                kinds.append('write')
            elif direct and len(oplist) == 1:
                kinds.append('direct')
                off, ln = int(oplist[0][1]), int(oplist[0][2])
                if a.k and ln and off // a.chunk != (off + ln - 1) // a.chunk:
                    bad.append('%s: a direct read across chunks' % what)
                elif a.k and ln:
                    raw = (off // a.chunk) % a.k
                    if shard is None or shard % zs != raw:
                        bad.append('%s: a read of data shard %d' % (what, raw))
                if shard is not None and shard % zs in nonprimary:
                    kinds.append('direct-np')
            elif direct:
                kinds.append('split')
            else:
                kinds.append('read')
            if direct and state == 'served':
                kinds += [k + '-served' for k in kinds]
            for kind in kinds:
                counts[(kind, o['tag'])] = counts.get((kind, o['tag']), 0) + 1

    for need in a.need:
        what, _, n = need.partition('=')
        kind, _, tag = what.partition(':')
        got = sum(v for (k, t), v in counts.items()
                  if k == kind and (not tag or t == tag))
        if got < int(n or 1):
            bad.append('NEED %s: %d seen, wanted at least %s' % (
                what, got, n or 1))
    for b in bad[:40]:
        print('OPS-CHECK', b)
    if len(bad) > 40:
        print('OPS-CHECK ... %d more' % (len(bad) - 40))
    print('OPS-CHECK client %s: %d ops checked (%d outside the epochs), %s: %s'
          % (a.client, seen, skipped,
             ' '.join('%s:%s=%d' % (k, t, v)
                      for (k, t), v in sorted(counts.items())) or 'none',
             'OK' if not bad else '%d problems' % len(bad)))
    return 1 if bad else 0


def main():
    if len(sys.argv) > 2 and sys.argv[1] == 'dump':
        return dump(sys.argv[2])
    if len(sys.argv) > 3 and sys.argv[1] == 'map':
        return objmap(sys.argv[2], sys.argv[3:])
    ap = argparse.ArgumentParser()
    ap.add_argument('cmd', choices=['check'])
    ap.add_argument('--client', required=True)
    ap.add_argument('--min-epoch', type=int, default=0)
    ap.add_argument('--max-epoch', type=int, default=0)
    ap.add_argument('--k', type=int, default=0)
    ap.add_argument('--chunk', type=int, default=4096)
    ap.add_argument('--zone-size', type=int, default=0)
    ap.add_argument('--nonprimary', default='')
    ap.add_argument('--no-direct', action='store_true')
    ap.add_argument('--need', action='append', default=[])
    ap.add_argument('ops')
    ap.add_argument('map')
    return check(ap.parse_args())


if __name__ == '__main__':
    sys.exit(main())
