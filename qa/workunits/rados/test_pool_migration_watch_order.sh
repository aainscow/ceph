#!/usr/bin/env bash
# One client's writes and watch reconnects must reach an object in the
# order the client sent them while the object's pool migrates.
#
# A librados client holds a watch on each of N objects and keeps small
# writes to each of them under way while their pool of 32 PGs migrates to
# 16 PGs.  With osd_debug_op_order, as vstart.sh and
# qa/tasks/ceph.conf.template set it, a primary aborts ("out of order op")
# when it is given an op of a client for an object after a later op of that
# client.  The test fails if an OSD goes down, if a write fails or if the
# migration does not end.
#
#   test_pool_migration_watch_order.sh [objects [writes in flight]]
#
# Needs a running cluster and the python rados module.
set -u
n=${1:-64} depth=${2:-4}
pool=migwatch.$$
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/client.py" <<'PY'
import os
import sys
import time

import rados

pool, n, stop, depth = sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4])
cluster = rados.Rados(conffile="")
cluster.conf_parse_env()
cluster.connect(timeout=60)
ioctx = cluster.open_ioctx(pool)
print("client.%d" % cluster.get_instance_id(), flush=True)
names = ["watched-%d" % i for i in range(n)]
watches = []
for name in names:
    ioctx.write_full(name, b"0" * 512)
    watches.append(ioctx.watch(name, lambda *a: b"", lambda err: None))
rounds = errors = 0
data = b"x" * 512
while not os.path.exists(stop):
    comps = [ioctx.aio_write(name, data, 0) for name in names for _ in range(depth)]
    for c in comps:
        c.wait_for_complete()
        if c.get_return_value() < 0:
            errors += 1
    rounds += 1
    time.sleep(0.01)
print("rounds=%d errors=%d" % (rounds, errors), flush=True)
sys.exit(1 if errors else 0)
PY

osds_down() {
    ceph osd dump -f json | python3 -c 'import json, sys
print(" ".join(str(o["osd"]) for o in json.load(sys.stdin)["osds"] if not o["up"]))'
}
# "migrating", "done" or "none" for the pool named $1
migration() {
    ceph osd dump -f json | python3 -c 'import json, sys
pools = json.load(sys.stdin)["pools"]
tip = next(p for p in pools if p["pool_name"] == sys.argv[1])
if "migration_src" in tip:
    print("migrating")
elif any(p.get("migration_target") == tip["pool"] for p in pools):
    print("done")
else:
    print("none")' "$1"
}

opt=enable_experimental_unrecoverable_data_corrupting_features
f=$(ceph config get mon $opt)
case ",${f//[ ;=]/,}," in
    *,poolmigration,*|*,\*,*) ;;
    *) ceph config set mon $opt "${f:+$f,}poolmigration" ;;
esac
ceph osd dump | grep -q '^flags .*require_pool_migration' ||
    ceph osd set-require-min-compat-client pool_migration > /dev/null 2>&1 ||
    ceph osd set-require-min-compat-client pool_migration --yes-i-really-mean-it > /dev/null 2>&1 ||
    ceph osd set-require-min-compat-client vampire --yes-i-really-mean-it > /dev/null || exit 2
sleep 2

ceph osd pool create $pool 32 32 replicated --autoscale-mode=off > /dev/null || exit 2
ceph osd pool application enable $pool rados > /dev/null
# something for the migration to move
rados -p $pool bench 3600 write -b 4096 -O 4096 -t 32 --max-objects 6000 \
    --no-cleanup --run-name fill > /dev/null
python3 "$tmp/client.py" $pool "$n" "$tmp/stop" "$depth" > "$tmp/client.log" 2>&1 &
client=$!
sleep 5
head -1 "$tmp/client.log"
ceph osd pool migrate $pool --pg_num 16 || { touch "$tmp/stop"; wait $client; exit 2; }
t0=$(date +%s) down= state=
while :; do
    down=$(osds_down)
    [ -z "$down" ] || break
    state=$(migration $pool)
    [ "$state" = migrating ] || break
    [ $(( $(date +%s) - t0 )) -lt 900 ] || break
    sleep 2
done
[ -n "$down" ] || sleep 5
down=$(osds_down)
touch "$tmp/stop"
for i in $(seq 60); do kill -0 $client 2> /dev/null || break; sleep 2; done
kill $client 2> /dev/null
wait $client
crc=$?
tail -1 "$tmp/client.log"
echo "migration $state after $(( $(date +%s) - t0 ))s"
if [ -n "$down" ]; then
    echo "FAIL: osd $down went down; look for 'out of order op' in its log"
    exit 1
fi
[ "$state" = done ] || { echo "FAIL: the migration did not end"; exit 1; }
[ $crc -eq 0 ] || { echo "FAIL: the client ended with $crc"; exit 1; }
echo OK
