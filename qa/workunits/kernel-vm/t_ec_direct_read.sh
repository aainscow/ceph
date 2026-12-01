#!/usr/bin/env bash
# EC direct and split reads return the data that was written, and the OSDs
# show that they were direct.
#
# An image on an optimized EC pool is written and read back whole and in
# ranges that lie inside one chunk, cross chunks, stripes and objects.
# Mapped without read_from_replica every read goes to the primary; mapped
# with read_from_replica=balance, single-chunk reads go to the chunk's shard
# and longer ones are split over the shards.  The OSDs' op histories must
# show no direct read in the first case, and in the second direct reads on
# several OSDs, with one object read from more than one of them.
set -e
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_keep_op_history

k=${KVT_EC_K:-4} m=${KVT_EC_M:-2}
pool=kvt-ecdr
cleanup() {
    rbd rm --no-progress rbd/kvt-ecdr-a > /dev/null 2>&1 || true
    rbd rm --no-progress rbd/kvt-ecdr-b > /dev/null 2>&1 || true
    kvt_pool_rm $pool
}
trap cleanup EXIT
cleanup
kvt_rbd_pool
kvt_ec_pool $pool "$k" "$m"
a=$(kvt_image rbd kvt-ecdr-a 64M $pool)
b=$(kvt_image rbd kvt-ecdr-b 64M $pool)
kvt_wait_clean

kvt_vm_run ecdr-primary rbd-io.cmd SPEC=rbd/kvt-ecdr-a OPTS= ||
    kvt_fail "data check through the primary"
kvt_osd_ops "$a" > "$KVT_OUT/ecdr-primary/osd-ops"
n=$(grep -c ec_direct_read "$KVT_OUT/ecdr-primary/osd-ops" || true)
[ "$n" = 0 ] || kvt_fail "$n direct reads without read_from_replica"
[ -s "$KVT_OUT/ecdr-primary/osd-ops" ] || kvt_fail "the OSDs remember no op on $a"

kvt_vm_run ecdr-balance rbd-io.cmd SPEC=rbd/kvt-ecdr-b OPTS=read_from_replica=balance ||
    kvt_fail "data check with read_from_replica=balance"
ops=$KVT_OUT/ecdr-balance/osd-ops
kvt_osd_ops "$b" > "$ops"
direct=$(grep -c ec_direct_read "$ops" || true)
osds=$(grep ec_direct_read "$ops" | cut -d' ' -f1 | sort -u | wc -l)
split=$(grep ec_direct_read "$ops" | cut -d' ' -f1,2 | sort -u | cut -d' ' -f2 |
        sort | uniq -d | wc -l)
echo "read_from_replica=balance: $direct direct reads on $osds OSDs, $split objects read from more than one OSD"
[ "$direct" -gt 0 ] || kvt_fail "no direct read with read_from_replica=balance"
[ "$osds" -gt 1 ] || kvt_fail "direct reads on $osds OSD only"
[ "$split" -gt 0 ] || kvt_fail "no object was read from more than one OSD: no split read"

kvt_end
