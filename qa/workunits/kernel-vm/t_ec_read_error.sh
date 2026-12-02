#!/usr/bin/env bash
# A shard that returns EIO does not break direct or split reads.
#
# The guest writes a range that covers every data shard of one object.  The
# host then makes one data shard's OSD return EIO for that object
# (BlueStore's read error injection).  A direct read of a chunk on that
# shard, and a split read with a sub-read on it, must fall back to the
# primary, which rebuilds the data from the other shards: every read
# returns what was written, and the primary's op history shows the reads
# that came back to it.
set -e
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_keep_op_history

k=${KVT_EC_K:-4} m=${KVT_EC_M:-2}
shard=${KVT_EIO_SHARD:-1}
pool=kvt-eio
cleanup() {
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

kvt_vm_start eio rbd-eio.cmd SPEC=rbd/kvt-eio OPTS=read_from_replica=balance OBJ=1
kvt_vm_wait_mark eio 'KVT-MARK WRITTEN' 600 || { kvt_vm_wait eio || true; exit 1; }
osd=$(ceph osd map $pool "$obj" -f json |
      python3 -c 'import json, sys; print(json.load(sys.stdin)["acting"][int(sys.argv[1])])' "$shard")
before=$(plain_reads)
up=$(ceph osd stat -f json | python3 -c 'import json, sys; print(json.load(sys.stdin)["num_up_osds"])')
echo "shard $shard of $obj is on osd.$osd: injecting read errors"
ceph tell "osd.$osd" injectdataerr $pool "$obj" "$shard"
kvt_vm_send eio go
kvt_vm_wait eio || kvt_fail "reads with a failing shard"
after=$(plain_reads)
echo "reads of $obj through the primary: $before before, $after after"
[ "$after" -gt "$before" ] || kvt_fail "no read fell back to the primary"
now=$(ceph osd stat -f json | python3 -c 'import json, sys; print(json.load(sys.stdin)["num_up_osds"])')
[ "$now" = "$up" ] || kvt_fail "$up OSDs were up before the error, $now after"

kvt_end
