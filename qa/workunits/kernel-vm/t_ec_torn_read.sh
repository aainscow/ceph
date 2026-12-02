#!/usr/bin/env bash
# A split read never returns a mix of two versions of an object.
#
# In the guest a writer overwrites 64 KiB of an image on an optimized EC
# pool, in turn with two patterns, while a reader reads the same range.  The
# range covers several chunks, so with read_from_replica=balance each read
# is split into one read per shard, and the shards are not written at the
# same instant.  The client asks for the object's version with every
# sub-read and reads again through the primary when they disagree; a read
# that holds both patterns means that check failed.
#
# A shard bounces reads of an object until it has heard that the last write
# committed, so the host writes filler to the pool all the while and the
# writer pauses a moment after each write.  The OSDs must show that shards
# served sub-reads of split reads on several OSDs, or the reads all went
# through the primary and the test showed nothing.
set -e
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_need_direct_reads
kvt_keep_op_history

k=${KVT_EC_K:-4} m=${KVT_EC_M:-2}
pool=kvt-torn
cleanup() {
    kvt_vm_kill_all
    kvt_settle_stop
    rbd rm --no-progress rbd/kvt-torn > /dev/null 2>&1 || true
    kvt_pool_rm $pool
}
trap cleanup EXIT
cleanup
kvt_rbd_pool
kvt_ec_pool $pool "$k" "$m"
prefix=$(kvt_image rbd kvt-torn 64M $pool)
kvt_wait_clean

kvt_settle_start $pool
kvt_vm_run torn torn.cmd SPEC=rbd/kvt-torn OPTS=read_from_replica=balance \
    N="${KVT_TORN_READS:-300}" || kvt_fail "torn, wrong or failed reads"
kvt_settle_stop
ops=$KVT_OUT/torn/osd-ops
kvt_osd_ops "$prefix" > "$ops"
split=$(awk '$3 ~ /ec_direct_read/ && $4 ~ /get-internal-versions/ && $5 == "served"' "$ops" | wc -l)
osds=$(awk '$3 ~ /ec_direct_read/ && $4 ~ /get-internal-versions/ && $5 == "served" { print $1 }' "$ops" |
       sort -u | wc -l)
echo "$split sub-reads of split reads served, on $osds OSDs"
[ "$osds" -gt 1 ] || kvt_fail "no split read was served by the shards (sub-reads on $osds OSDs)"

kvt_end
