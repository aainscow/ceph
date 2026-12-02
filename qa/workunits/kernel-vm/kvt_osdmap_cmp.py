#!/usr/bin/env python3
"""Compare a kernel client's /sys/kernel/debug/ceph/*/osdmap with the
cluster's map of the same epoch.

usage: kvt_osdmap_cmp.py [--crush-loc TYPE:NAME]... [--require KIND[=N]]...
                         <debugfs osdmap> <osd dump json> [<osd tree json>]

The debugfs text has its tabs turned into spaces.  <osd dump json> is
`ceph osd dump <epoch> -f json` and <osd tree json> `ceph osd tree <epoch>
-f json` of the epoch on the first debugfs line.  --crush-loc gives the
crush_location the client was mapped with, for the CRUSH locality column of
the osd lines.  --require KIND=N fails unless the map holds at least N of
KIND (see COUNTS).  Prints MISMATCH lines and a summary; exits 1 on any
mismatch or unmet requirement.
"""
import argparse
import ipaddress
import json
import re
import sys

FLAG_EC_OPTIMIZATIONS = 1 << 19
COUNTS = ('pg_temp', 'primary_temp', 'pg_upmap', 'pg_upmap_items',
          'pg_upmap_primary', 'migrating', 'migrated', 'zones', 'ec_optimized',
          'ec_plain', 'replicated', 'nonprimary', 'osd_down')


def pgid(s):
    pool, seed = s.split('.')
    return int(pool), int(seed, 16)


def ints(s):
    return [int(x) for x in s.split(',')] if s else []


def parse_kernel(path):
    k = {'pools': {}, 'mig': {}, 'osds': {}, 'pg_temp': {}, 'primary_temp': {},
         'pg_upmap': {}, 'pg_upmap_items': {}, 'pg_upmap_primary': {},
         'unknown': []}
    pats = [
        ('epoch', r'epoch (\d+) barrier (\d+) flags 0x([0-9a-f]+)$'),
        ('pool', r"pool (-?\d+) '(.*)' type (\d+) size (\d+) min_size (\d+) "
                 r"pg_num (\d+) pg_num_mask (-?\d+) flags 0x([0-9a-f]+) "
                 r"lfor (\d+) read_tier (-?\d+) write_tier (-?\d+)$"),
        ('mig', r'pool_migration (-?\d+) src (-?\d+) target (-?\d+) '
                r'root (-?\d+) lowest_migrated_pg ([0-9a-f]+) '
                r'migrating_pgs \[([0-9a-f,]*)\]$'),
        ('osd', r'osd(\d+)\s+(.*?)\s+(\d+)%\s+\(([^)]*)\)\s+(\d+)%\s+(-?\d+)$'),
        ('pg_temp', r'pg_temp (\d+\.[0-9a-f]+) \[([-\d,]*)\]$'),
        ('primary_temp', r'primary_temp (\d+\.[0-9a-f]+) (-?\d+)$'),
        ('pg_upmap', r'pg_upmap (\d+\.[0-9a-f]+) \[([-\d,]*)\]$'),
        ('pg_upmap_items', r'pg_upmap_items (\d+\.[0-9a-f]+) \[([-\d>,]*)\]$'),
        ('pg_upmap_primary', r'pg_upmap_primary (\d+\.[0-9a-f]+) (-?\d+)$'),
    ]
    with open(path) as f:
        lines = [ln.strip() for ln in f.read().splitlines()]
    for line in lines:
        if not line:
            continue
        for kind, pat in pats:
            m = re.match(pat, line)
            if m:
                break
        else:
            k['unknown'].append(line)
            continue
        g = m.groups()
        if kind == 'epoch':
            k['epoch'], k['flags'] = int(g[0]), int(g[2], 16)
        elif kind == 'pool':
            k['pools'][int(g[0])] = {
                'name': g[1], 'type': int(g[2]), 'size': int(g[3]),
                'min_size': int(g[4]), 'pg_num': int(g[5]),
                'pg_num_mask': int(g[6]), 'flags': int(g[7], 16),
                'lfor': int(g[8]), 'read_tier': int(g[9]),
                'write_tier': int(g[10])}
        elif kind == 'mig':
            k['mig'][int(g[0])] = {
                'src': int(g[1]), 'target': int(g[2]), 'root': int(g[3]),
                'lowest': int(g[4], 16),
                'pgs': [int(x, 16) for x in g[5].split(',') if x]}
        elif kind == 'osd':
            k['osds'][int(g[0])] = {
                'addr': g[1], 'weight': int(g[2]), 'state': g[3],
                'affinity': int(g[4]), 'locality': int(g[5])}
        elif kind in ('pg_temp', 'pg_upmap'):
            k[kind][pgid(g[0])] = ints(g[1])
        elif kind == 'pg_upmap_items':
            k[kind][pgid(g[0])] = [tuple(int(x) for x in p.split('->'))
                                   for p in g[1].split(',') if p]
        else:
            k[kind][pgid(g[0])] = int(g[1])
    return k


def norm_addr(ip, port):
    try:
        ip = str(ipaddress.ip_address(ip.strip('[]')))
    except ValueError:
        pass
    return '%s:%s' % (ip, port)


def expected_localities(tree, locs):
    nodes = {n['id']: n for n in tree.get('nodes', [])}
    parent = {}
    for n in nodes.values():
        for c in n.get('children', []):
            parent[c] = n['id']
    out = {}
    for osd in (i for i in nodes if i >= 0):
        loc, item = -1, osd
        while item in parent:
            item = parent[item]
            n = nodes[item]
            if (n['type'], n['name']) in locs:
                loc = n['type_id']
                break
        out[osd] = loc
    return out


def primary_temps(d):
    pt = d.get('primary_temp', [])
    if pt and isinstance(pt[0], dict):
        return {pgid(e['pgid']): int(e['osd']) for e in pt}
    return {pgid(p): int(o) for p, o in zip(pt[0::2], pt[1::2])}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--crush-loc', action='append', default=[])
    ap.add_argument('--require', action='append', default=[])
    ap.add_argument('kernel')
    ap.add_argument('dump')
    ap.add_argument('tree', nargs='?')
    a = ap.parse_args()

    k = parse_kernel(a.kernel)
    with open(a.dump) as f:
        d = json.load(f)
    tree = None
    if a.tree:
        with open(a.tree) as f:
            tree = json.load(f)
    bad = []

    def mismatch(what, kernel, cluster):
        bad.append('MISMATCH %s: kernel %s, cluster %s' % (what, kernel, cluster))

    for line in k['unknown']:
        bad.append('MISMATCH unknown debugfs line: %r' % line)
    if k.get('epoch') != d['epoch']:
        mismatch('epoch', k.get('epoch'), d['epoch'])
    if k.get('flags') != d['flags_num']:
        mismatch('map flags', hex(k.get('flags') or 0), hex(d['flags_num']))

    counts = dict.fromkeys(COUNTS, 0)
    jpools = {p['pool']: p for p in d['pools']}
    if set(k['pools']) != set(jpools):
        mismatch('pool ids', sorted(k['pools']), sorted(jpools))
    for pid, p in sorted(jpools.items()):
        kp = k['pools'].get(pid)
        pg_num = int(p['pg_num'])
        want = {
            'name': p['pool_name'], 'type': int(p['type']),
            'size': int(p['size']), 'min_size': int(p['min_size']),
            'pg_num': pg_num,
            'pg_num_mask': (1 << (pg_num - 1).bit_length()) - 1,
            'flags': int(p['flags']),
            'lfor': int(p['last_force_op_resend_prenautilus']),
            'read_tier': int(p['read_tier']),
            'write_tier': int(p['write_tier'])}
        if kp is not None:
            for f, v in want.items():
                if kp[f] != v:
                    mismatch('pool %d %s' % (pid, f), kp[f], v)
        migrating = sorted(int(s, 16) for _, s in
                           re.findall(r'(\d+)\.([0-9a-f]+)',
                                      str(p.get('migrating_pgs', ''))))
        has_mig = any(f in p for f in
                      ('migration_src', 'migration_target', 'migration_root'))
        km = k['mig'].get(pid)
        if has_mig != (km is not None):
            mismatch('pool %d pool_migration line' % pid,
                     'present' if km else 'absent',
                     'present' if has_mig else 'absent')
        if has_mig and km is not None:
            wm = {'src': int(p.get('migration_src', -1)),
                  'target': int(p.get('migration_target', -1)),
                  'root': int(p.get('migration_root', -1)),
                  'lowest': int(p['lowest_migrated_pg']),
                  'pgs': migrating}
            for f, v in wm.items():
                if f == 'pgs' and km[f] != sorted(km[f]):
                    mismatch('pool %d migrating_pgs order' % pid, km[f],
                             'ascending')
                if km[f] != v:
                    mismatch('pool %d migration %s' % (pid, f), km[f], v)
        if 'migration_target' in p:
            if migrating:
                counts['migrating'] += 1
            elif int(p['lowest_migrated_pg']) == 0:
                counts['migrated'] += 1
        if int(p.get('num_zones', 1)) > 1:
            counts['zones'] += 1
        if int(p['type']) == 3:
            if int(p['flags']) & FLAG_EC_OPTIMIZATIONS:
                counts['ec_optimized'] += 1
            else:
                counts['ec_plain'] += 1
        elif int(p['type']) == 1:
            counts['replicated'] += 1
        if str(p.get('nonprimary_shards', '{}')) not in ('', '{}', '[]'):
            counts['nonprimary'] += 1

    jos = {o['osd']: o for o in d['osds']}
    if len(k['osds']) != int(d['max_osd']):
        mismatch('osd lines', len(k['osds']), 'max_osd %s' % d['max_osd'])
    locs = set()
    for cl in a.crush_loc:
        for pair in cl.split('|'):
            t, n = pair.split(':', 1)
            locs.add((t, n))
    want_loc = expected_localities(tree, locs) if tree else {}
    for i in range(int(d['max_osd'])):
        ko = k['osds'].get(i)
        if ko is None:
            continue
        jo = jos.get(i)
        if jo is None:
            if ko['state'] != "doesn't exist":
                mismatch('osd%d state' % i, ko['state'], "doesn't exist")
            continue
        up = int(jo['up']) == 1
        if not up:
            counts['osd_down'] += 1
        state = 'exists, up' if up else 'exists'
        if ko['state'] != state:
            mismatch('osd%d state' % i, ko['state'], state)
        for f, jf in (('weight', 'weight'), ('affinity', 'primary_affinity')):
            raw = int(round(float(jo[jf]) * 0x10000))
            if ko[f] != (raw * 100) >> 16:
                mismatch('osd%d %s%%' % (i, f), ko[f], (raw * 100) >> 16)
        m = re.match(r'\((\d+)\)(.*):(\d+)$', ko['addr'])
        if not m:
            mismatch('osd%d address' % i, ko['addr'], 'type, ip and port')
        elif up:
            atype = {'1': 'v1', '2': 'v2'}.get(m.group(1), m.group(1))
            jaddrs = [norm_addr(*x['addr'].rsplit(':', 1))
                      for x in jo['public_addrs']['addrvec']
                      if x['type'] == atype]
            kaddr = norm_addr(m.group(2), m.group(3))
            if kaddr not in jaddrs:
                mismatch('osd%d %s address' % (i, atype), kaddr, jaddrs)
        if tree is not None and ko['locality'] != want_loc.get(i, -1):
            mismatch('osd%d CRUSH locality' % i, ko['locality'],
                     want_loc.get(i, -1))

    jmaps = {
        'pg_temp': {pgid(e['pgid']): [int(x) for x in e['osds']]
                    for e in d.get('pg_temp', [])},
        'primary_temp': primary_temps(d),
        'pg_upmap': {pgid(e['pgid']): [int(x) for x in e['osds']]
                     for e in d.get('pg_upmap', [])},
        'pg_upmap_items': {pgid(e['pgid']): [(int(x['from']), int(x['to']))
                                             for x in e['mappings']]
                           for e in d.get('pg_upmap_items', [])},
        'pg_upmap_primary': {pgid(e['pgid']): int(e['primary_osd'])
                             for e in d.get('pg_upmap_primaries', [])},
    }
    for kind, jm in jmaps.items():
        km = k[kind]
        counts[kind] = len(jm)
        for pg in sorted(set(km) | set(jm)):
            if km.get(pg) != jm.get(pg):
                mismatch('%s %d.%x' % (kind, pg[0], pg[1]), km.get(pg),
                         jm.get(pg))

    for r in a.require:
        kind, _, n = r.partition('=')
        n = int(n or 1)
        if kind not in counts:
            bad.append('REQUIRE unknown kind %s' % kind)
        elif counts[kind] < n:
            bad.append('REQUIRE %s: %d in the map, wanted at least %d' %
                       (kind, counts[kind], n))

    for b in bad[:50]:
        print(b)
    if len(bad) > 50:
        print('... %d more' % (len(bad) - 50))
    print('OSDMAP-CMP epoch %s: %d pools, %d osds; %s: %s' % (
        d['epoch'], len(jpools), len(k['osds']),
        ' '.join('%s=%d' % (c, counts[c]) for c in COUNTS),
        'OK' if not bad else '%d problems' % len(bad)))
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main())
