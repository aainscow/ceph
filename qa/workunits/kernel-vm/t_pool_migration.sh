#!/usr/bin/env bash
# I/O and a watch follow a pool migration.
#
# A guest writes and verifies an image in a loop while its pool migrates to
# a new pool with fewer PGs.  Every read and write must go on returning the
# right data: the client follows each PG from the source pool to the target
# as it moves.  The host starts the loop, starts the migration once a cycle
# has passed, and stops the loop when the migration is done.
#
# rep (the default): the whole image, header included, is in a replicated
# pool that migrates.  Afterwards the host resizes the image; the guest only
# sees the new size if its watch on the header followed the migration.
# ec: the image's data is in an optimized EC pool that migrates to another
# one, read with read_from_replica=balance.  The header stays in pool rbd,
# so this run checks data only.
#
# Needs a Ceph with pool migration that admits the kernel while a pool
# migrates (ceph PR 73794).
set -e
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_kernel_has 'DEFINE_CEPH_FEATURE\( *54, *4, *POOL_MIGRATION' ||
    kvt_die "kernel $KVT_SHA cannot follow a pool migration"

kind=${1:-rep}
src=kvt-mig
vm=mig-$kind
k=${KVT_EC_K:-4} m=${KVT_EC_M:-2}
feat=enable_experimental_unrecoverable_data_corrupting_features

pools() {
    ceph osd pool ls detail -f json | python3 -c '
import json, sys
for p in json.load(sys.stdin):
    n = p["pool_name"]
    if n == sys.argv[1] or n.startswith(".migrate"):
        print(n)' $src
}
# 0: migrating, 1: done, 2: the pool is gone
migrating() {
    ceph osd pool ls detail -f json | python3 -c '
import json, sys
p = [p for p in json.load(sys.stdin) if p["pool_name"] == sys.argv[1]]
if not p:
    sys.exit(2)
sys.exit(0 if "migration_src" in p[0] else 1)' $src
}
cleanup() {
    kvt_vm_kill_all
    rbd rm --no-progress rbd/kvt-mig > /dev/null 2>&1 || true
    for p in $(pools); do kvt_pool_rm "$p"; done
    ceph config rm mon mon_pool_migration_max_pg_ratio > /dev/null 2>&1 || true
    ceph config rm global $feat > /dev/null 2>&1 || true
}
trap cleanup EXIT
cleanup
# the monitors only migrate pools with this set (a job sets it in ceph.conf)
ceph config set global $feat poolmigration
# one PG at a time, so that the guest works through the whole migration
ceph config set mon mon_pool_migration_max_pg_ratio "${KVT_MIG_RATIO:-0}"

if [ "$kind" = ec ]; then
    kvt_rbd_pool
    kvt_ec_pool $src "$k" "$m" 4096 rbd 32
    kvt_image rbd kvt-mig 2G $src > /dev/null
    spec=rbd/kvt-mig
    opts=${KVT_MIG_OPTS:-read_from_replica=balance}
    wait_resize=0
    read -r -a margs <<< "${KVT_MIG_ARGS:---pg_num 8 --pool_type erasure --erasure_code_profile kvt-$src --enable-ec-optimizations}"
else
    ceph osd pool create $src 32 32 replicated > /dev/null
    rbd pool init $src
    kvt_image $src kvt-mig 2G > /dev/null
    spec=$src/kvt-mig
    opts=${KVT_MIG_OPTS:-}
    wait_resize=600
    read -r -a margs <<< "${KVT_MIG_ARGS:---pg_num 8}"
fi
# newer monitors take the feature by name, older ones want the release
ceph osd set-require-min-compat-client pool_migration ||
    ceph osd set-require-min-compat-client pool_migration --yes-i-really-mean-it ||
    ceph osd set-require-min-compat-client vampire --yes-i-really-mean-it
kvt_wait_clean

limit=${KVT_MIG_TIMEOUT:-1800}
KVT_TIMEOUT=$((limit + 1800)) kvt_vm_start "$vm" mig-loop.cmd SPEC=$spec OPTS="$opts" \
    OBJS="${KVT_MIG_OBJS:-48}" HOSTCTL=1 WAIT_RESIZE=$wait_resize
con=$KVT_OUT/$vm/console
kvt_vm_wait_mark "$vm" 'MIG-READY' 900 || { kvt_vm_wait "$vm" || true; exit 1; }
kvt_vm_send "$vm" go
kvt_vm_wait_mark "$vm" 'MIG-CYCLE 1 ' 900 || { kvt_vm_wait "$vm" || true; exit 1; }

echo "migrating: ceph osd pool migrate $src ${margs[*]}"
t0=$(date +%s)
ceph osd pool migrate $src "${margs[@]}"
before=$(grep -c 'MIG-CYCLE' "$con" || true)
while :; do
    rc=0
    migrating || rc=$?
    [ $rc = 0 ] || break
    kvt_vm_running "$vm" || break
    [ $(( $(date +%s) - t0 )) -lt "$limit" ] ||
        { kvt_fail "the migration did not finish in ${limit}s"; break; }
    sleep 2
done
[ $rc != 2 ] || kvt_fail "pool $src is gone"
during=$(( $(grep -c 'MIG-CYCLE' "$con" || true) - before ))
echo "migration took $(( $(date +%s) - t0 ))s; the guest finished $during cycles in it"
[ "$during" -gt 0 ] || kvt_fail "no cycle ended while the pool migrated"

if kvt_vm_running "$vm"; then
    kvt_vm_send "$vm" stop
    kvt_vm_wait_mark "$vm" 'MIG-LOOP-DONE|MIG FAIL' 900 || true
    [ $wait_resize = 0 ] || rbd resize --no-progress --size 2100M $spec
fi
kvt_vm_wait "$vm" || kvt_fail "the guest's I/O or its resize check"
grep -E 'MIG-(RESIZE|LOOP)|MIG (OK|FAIL)' "$con" | tail -5

kvt_end
