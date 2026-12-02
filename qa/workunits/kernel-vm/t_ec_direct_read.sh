#!/usr/bin/env bash
# EC direct and split reads return the data that was written, and the OSDs
# show that the shards served them.
#
# An image on an optimized EC pool is written and read back whole and in
# ranges that lie inside one chunk, cross chunks, stripes and objects.
# Mapped without read_from_replica every read goes to the primary.  Mapped
# with read_from_replica=balance, a single-chunk read goes to the chunk's
# shard and a longer one is split into one read per shard, each with a
# request for the object's version.
#
# A shard only serves an object once it has heard that the object's last
# write committed, which the next write to the PG tells it; until then it
# bounces the read and the client reads through the primary.  So between
# the guest's writes and its reads the host writes filler to every PG.
#
# The OSDs' op histories must show no direct read in the first case; in
# the second, direct reads that shards served on several OSDs, and split
# reads (the ones with a version request) on several OSDs.
set -e
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_need_direct_reads
kvt_keep_op_history

k=${KVT_EC_K:-4} m=${KVT_EC_M:-2}
pool=kvt-ecdr
cleanup() {
    kvt_vm_kill_all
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

# run <vm> <image> <map options>: the data check, with filler in between
run() {
    kvt_vm_start "$1" rbd-io.cmd SPEC="rbd/$2" OPTS="$3" PAUSE=1
    if kvt_vm_wait_mark "$1" 'KVT-MARK WRITTEN' 900; then
        kvt_settle $pool
        kvt_vm_send "$1" go
    fi
    kvt_vm_wait "$1"
}

run ecdr-primary kvt-ecdr-a "" || kvt_fail "data check through the primary"
kvt_osd_ops "$a" > "$KVT_OUT/ecdr-primary/osd-ops"
n=$(grep -c ec_direct_read "$KVT_OUT/ecdr-primary/osd-ops" || true)
[ "$n" = 0 ] || kvt_fail "$n direct reads without read_from_replica"
[ -s "$KVT_OUT/ecdr-primary/osd-ops" ] || kvt_fail "the OSDs remember no op on $a"

run ecdr-balance kvt-ecdr-b read_from_replica=balance ||
    kvt_fail "data check with read_from_replica=balance"
ops=$KVT_OUT/ecdr-balance/osd-ops
kvt_osd_ops "$b" > "$ops"
served=$(awk '$3 ~ /ec_direct_read/ && $5 == "served"' "$ops" | wc -l)
bounced=$(awk '$3 ~ /ec_direct_read/ && $5 == "bounced"' "$ops" | wc -l)
osds=$(awk '$3 ~ /ec_direct_read/ && $5 == "served" { print $1 }' "$ops" | sort -u | wc -l)
split=$(awk '$3 ~ /ec_direct_read/ && $4 ~ /get-internal-versions/ && $5 == "served"' "$ops" | wc -l)
split_osds=$(awk '$3 ~ /ec_direct_read/ && $4 ~ /get-internal-versions/ && $5 == "served" { print $1 }' "$ops" |
             sort -u | wc -l)
echo "read_from_replica=balance: $served direct reads served on $osds OSDs ($bounced bounced);" \
     "$split of them sub-reads of split reads, on $split_osds OSDs"
[ "$served" -gt 0 ] || kvt_fail "no shard served a direct read"
[ "$osds" -gt 1 ] || kvt_fail "direct reads were served on $osds OSD only"
[ "$split_osds" -gt 1 ] || kvt_fail "split reads were served on $split_osds OSDs: no read was split"

kvt_end
