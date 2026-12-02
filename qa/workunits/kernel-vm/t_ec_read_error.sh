#!/usr/bin/env bash
# A shard that returns EIO does not break direct or split reads.
#
# The guest writes a range that covers every data shard of one object, and
# the host writes filler to the pool so that the shards serve reads of it.
# The host then makes one data shard's OSD return EIO for that object
# (BlueStore's read error injection).  A direct read of a chunk on that
# shard, and a split read with a sub-read on it, must fall back to the
# primary, which rebuilds the data from the other shards.
#
# Every read must return what was written.  The op histories must show that
# direct reads reached the failing shard after the injection (the OSD
# started on them, so the error came from the store and not from a shard
# that was not ready), and that reads of the object came back to the
# primary.
set -e
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_need_direct_reads
kvt_keep_op_history

k=${KVT_EC_K:-4} m=${KVT_EC_M:-2}
shard=${KVT_EIO_SHARD:-1}
pool=kvt-eio
cleanup() {
    kvt_vm_kill_all
    rbd rm --no-progress rbd/kvt-eio > /dev/null 2>&1 || true
    kvt_pool_rm $pool
    ceph config rm osd bluestore_debug_inject_read_err > /dev/null 2>&1 || true
}
trap cleanup EXIT
cleanup
ceph config set osd bluestore_debug_inject_read_err true
kvt_rbd_pool
kvt_ec_pool $pool "$k" "$m"
prefix=$(kvt_image rbd kvt-eio 64M $pool)
obj=$prefix.0000000000000001
kvt_wait_clean

# reads of the object that did not go direct to a shard
plain_reads() {
    kvt_osd_ops "$obj" | awk '$3 !~ /ec_direct_read/ && $4 ~ /read/' | wc -l
}
# direct reads of the object that the failing shard's OSD started on
shard_reads() {
    kvt_osd_ops "$obj" | awk -v o="$osd" '$1 == o && $3 ~ /ec_direct_read/ && $5 == "served"' | wc -l
}

kvt_vm_start eio rbd-eio.cmd SPEC=rbd/kvt-eio OPTS=read_from_replica=balance OBJ=1
kvt_vm_wait_mark eio 'KVT-MARK WRITTEN' 900 || { kvt_vm_wait eio || true; exit 1; }
kvt_settle $pool
osd=$(ceph osd map $pool "$obj" -f json |
      python3 -c 'import json, sys; print(json.load(sys.stdin)["acting"][int(sys.argv[1])])' "$shard")
plain0=$(plain_reads)
shard0=$(shard_reads)
up=$(ceph osd stat -f json | python3 -c 'import json, sys; print(json.load(sys.stdin)["num_up_osds"])')
echo "shard $shard of $obj is on osd.$osd: injecting read errors"
ceph tell "osd.$osd" injectdataerr $pool "$obj" "$shard"
kvt_vm_send eio go
kvt_vm_wait eio || kvt_fail "reads with a failing shard"
plain1=$(plain_reads)
shard1=$(shard_reads)
echo "direct reads that reached the failing shard: $((shard1 - shard0));" \
     "reads of the object through the primary: $((plain1 - plain0))"
[ "$shard1" -gt "$shard0" ] || kvt_fail "no direct read reached the failing shard on osd.$osd"
[ "$plain1" -gt "$plain0" ] || kvt_fail "no read fell back to the primary"
now=$(ceph osd stat -f json | python3 -c 'import json, sys; print(json.load(sys.stdin)["num_up_osds"])')
[ "$now" = "$up" ] || kvt_fail "$up OSDs were up before the error, $now after"

kvt_end
