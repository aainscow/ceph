#!/usr/bin/env bash
# I/O and a watch follow a pool migration.
#
# A guest writes and verifies an image in a loop while its pool migrates to
# a new pool with fewer PGs.  Every read and write must go on returning the
# right data: the client follows each PG from the source pool to the target
# as it moves.  When the migration is done the host resizes the image; the
# guest only sees the new size if its watch on the image header moved too.
#
# KVT_MIG_SRC is the source pool: rep (default) or ec for an optimized EC
# data pool.  KVT_MIG_ARGS are the arguments of "ceph osd pool migrate".
set -e
. "$(dirname "$0")/lib.sh"
kvt_setup

src=kvt-mig
kind=${KVT_MIG_SRC:-rep}
k=${KVT_EC_K:-4} m=${KVT_EC_M:-2}
read -r -a margs <<< "${KVT_MIG_ARGS:---pg_num 8}"

pools() {
    ceph osd pool ls detail -f json | python3 -c '
import json, sys
for p in json.load(sys.stdin):
    n = p["pool_name"]
    if n == sys.argv[1] or n.startswith(".migrate"):
        print(n)' $src
}
migrating() {
    ceph osd pool ls detail -f json | python3 -c '
import json, sys
p = [p for p in json.load(sys.stdin) if p["pool_name"] == sys.argv[1]][0]
sys.exit(0 if "migration_src" in p else 1)' $src
}
cleanup() {
    rbd rm --no-progress rbd/kvt-mig > /dev/null 2>&1 || true
    for p in $(pools); do kvt_pool_rm "$p"; done
}
trap cleanup EXIT
cleanup
kvt_rbd_pool
if [ "$kind" = ec ]; then
    ceph osd erasure-code-profile set "kvt-$src" k="$k" m="$m" \
        crush-failure-domain=osd > /dev/null
    ceph osd pool create $src 32 32 erasure "kvt-$src" > /dev/null
    ceph osd pool set $src allow_ec_overwrites true > /dev/null
    ceph osd pool set $src allow_ec_optimizations true > /dev/null
else
    ceph osd pool create $src 32 32 replicated > /dev/null
fi
ceph osd pool application enable $src rbd > /dev/null
kvt_image rbd kvt-mig 2G $src > /dev/null
# one PG at a time, so that the guest works through the whole migration
ceph config set mon mon_pool_migration_max_pg_ratio "${KVT_MIG_RATIO:-0}"
ceph osd set-require-min-compat-client pool_migration > /dev/null 2>&1 ||
    ceph osd set-require-min-compat-client pool_migration --yes-i-really-mean-it
kvt_wait_clean

kvt_vm_start mig mig-loop.cmd SPEC=rbd/kvt-mig \
    OPTS="${KVT_MIG_OPTS:-read_from_replica=balance}" \
    CYCLES="${KVT_MIG_CYCLES:-8}" OBJS="${KVT_MIG_OBJS:-48}" WAIT_RESIZE=300
kvt_vm_wait_mark mig '^MIG-READY' 600 || { kvt_vm_wait mig || true; exit 1; }

echo "migrating: ceph osd pool migrate $src ${margs[*]}"
t0=$(date +%s)
ceph osd pool migrate $src "${margs[@]}"
before=$(grep -c '^MIG-CYCLE' "$KVT_OUT/mig/console" || true)
while migrating; do
    kvt_vm_running mig || break
    [ $(( $(date +%s) - t0 )) -lt "${KVT_MIG_TIMEOUT:-1800}" ] ||
        { kvt_fail "the migration did not finish"; break; }
    sleep 2
done
during=$(( $(grep -c '^MIG-CYCLE' "$KVT_OUT/mig/console" || true) - before ))
echo "migration took $(( $(date +%s) - t0 ))s; the guest finished $during cycles in it"
[ "$during" -gt 0 ] || kvt_fail "no cycle ran while the pool migrated"

kvt_vm_wait_mark mig '^MIG-LOOP-DONE|^MIG FAIL' 1800 || true
rbd resize --no-progress --size 2100M rbd/kvt-mig
kvt_vm_wait mig || kvt_fail "the guest's I/O or its resize check"
grep -E '^MIG' "$KVT_OUT/mig/console" | tail -15

kvt_end
