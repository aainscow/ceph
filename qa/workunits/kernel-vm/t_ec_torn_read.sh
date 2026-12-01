#!/usr/bin/env bash
# A split read never returns a mix of two versions of an object.
#
# In the guest a writer overwrites 64 KiB of an image on an optimized EC
# pool, in turn with two patterns, while a reader reads the same range.  The
# range covers several chunks, so with read_from_replica=balance each read
# is split into one read per shard, and the shards are not written at the
# same instant.  The client asks the primary for the object's version with
# the sub-reads and reads again through the primary when they differ; a
# read that holds both patterns means that check failed.  The OSDs must
# show that the reads were split, or the test proved nothing.
set -e
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_keep_op_history

k=${KVT_EC_K:-4} m=${KVT_EC_M:-2}
pool=kvt-torn
cleanup() {
    rbd rm --no-progress rbd/kvt-torn > /dev/null 2>&1 || true
    kvt_pool_rm $pool
}
trap cleanup EXIT
cleanup
kvt_rbd_pool
kvt_ec_pool $pool "$k" "$m"
prefix=$(kvt_image rbd kvt-torn 64M $pool)
kvt_wait_clean

kvt_vm_run torn torn.cmd SPEC=rbd/kvt-torn OPTS=read_from_replica=balance \
    N="${KVT_TORN_READS:-300}" || kvt_fail "torn or wrong reads"
ops=$KVT_OUT/torn/osd-ops
kvt_osd_ops "$prefix" > "$ops"
osds=$(grep ec_direct_read "$ops" | cut -d' ' -f1 | sort -u | wc -l)
echo "direct reads on $osds OSDs"
[ "$osds" -gt 1 ] || kvt_fail "the reads were not split (direct reads on $osds OSDs)"

kvt_end
