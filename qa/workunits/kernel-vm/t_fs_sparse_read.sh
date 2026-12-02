#!/usr/bin/env bash
# CephFS split reads of sparse files put each shard's extents in place, zero
# the holes and stop where the object or the file ends; a split read of an
# object that was never written returns zeros without asking the primary.
#
# A directory of the file system is put on an optimized EC 2+1 data pool
# with 16 KiB chunks.  Its files are written with O_DIRECT so that the range
# from 4 KiB into chunk 0 to 4 KiB into chunk 3 of their second object has
# the layouts of the split_read_sparse_test KUnit case: all data, holes
# inside chunks, a leading hole, nothing on one shard, nothing at all, and
# the object ending inside the range (at the end of the file, and with the
# file going on).  Another file never writes its second object, and one has
# 4 KiB of data and 4 KiB of hole all through its first MiB, which makes
# each shard send more extents than a sub-read's map and the reader's map
# start with (split_read_sparse_many_test).  The host flushes the MDS
# journal, so that the files' backtraces are written, and the guest writes
# filler so that the shards serve the files (part3.md, "Settle").
#
# Guests then read the ranges back with O_DIRECT, on a mount with sparseread
# and on one without, both with read_from_replica=balance.  Every read must
# match a model of the file; the kernel's dynamic debug lines must show a
# split read over both shards that completed (a read that went to the
# primary is retried after more filler), the sub-reads of the absent object
# must have said -ENOENT, and on the sparseread mount the shards must have
# sent more than 16 and 34 extents for the "many" reads.  Each range is also
# read right after a read that leaves 0xa5 in the buffer, so that a hole the
# kernel does not zero shows.  The OSDs' op histories must show that the
# second object of every file was read directly from two OSDs, and the
# absent one never through the primary.
set -e
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_keep_op_history

pool=kvt-fssp
fs=$(kvt_fs)
cleanup() {
    kvt_vm_kill_all
    kvt_fs_pool_rm $pool
}
trap cleanup EXIT
cleanup

# kvt_osd_ops with "?" allowed in the flags: the OSD prints flag bits it has
# no name for as "???", and split sub-reads carry two of them (FAIL_ON_EAGAIN,
# FORCE_OSD), so kvt_osd_ops does not see split reads.
fs_osd_ops() {
    local prefix=$1 osd
    for osd in $(ceph osd ls); do
        ceph tell "osd.$osd" dump_historic_ops 2>/dev/null |
        python3 -c '
import json, re, sys
osd, prefix = sys.argv[1], sys.argv[2]
for op in json.load(sys.stdin).get("ops", []):
    d = op.get("description", "")
    m = re.search(r":(" + re.escape(prefix) + r"[^: ]*):\S* (\[.*?\]).* ([a-z_+?]+) e\d+", d)
    if m:
        print(osd, m.group(1), m.group(3), m.group(2).replace(" ", "_"))
' "$osd" "$prefix" || kvt_log "no op history from osd.$osd"
    done
}

kvt_fs_ec_pool $pool 2 1 16384
kvt_wait_clean

kvt_vm_start fssp-write fs-sparse.cmd PHASE=write POOL=$pool TAG=write MOPTS=nopoolperm
kvt_vm_wait_mark fssp-write 'KVT-MARK FSSP-WRITTEN' 900 ||
    { kvt_vm_wait fssp-write || true; echo "FAIL: the files were not written"; exit 1; }
# The MDS writes a new file's backtrace to its first object when the journal
# segment is flushed: a write that the shards would not serve reads after.
ceph tell "mds.$fs:0" flush journal > /dev/null 2>&1 ||
    kvt_log "could not flush the journal of mds.$fs:0"
kvt_vm_send fssp-write settle
kvt_vm_wait fssp-write || { echo "FAIL: writing the files"; exit 1; }
inos=$KVT_OUT/fssp-write/inos
sed -n 's/.*KVT-MARK FSSP-INO \([a-z0-9]*\) \([0-9a-f]*\).*/\1 \2/p' \
    "$KVT_OUT/fssp-write/console" > "$inos"
[ "$(wc -l < "$inos")" = 9 ] || { echo "FAIL: $(wc -l < "$inos") inode numbers from the guest"; exit 1; }

kvt_vm_run fssp-sparse fs-sparse.cmd PHASE=read POOL=$pool TAG=sparse SPARSE=1 \
    MOPTS=nopoolperm,sparseread,read_from_replica=balance || kvt_fail "split sparse reads"
kvt_vm_run fssp-plain fs-sparse.cmd PHASE=read POOL=$pool TAG=plain SPARSE=0 \
    MOPTS=nopoolperm,read_from_replica=balance || kvt_fail "plain split reads"

# CephFS data objects are <inode hex>.<object number, 8 hex digits>
prefix=$(awk 'NR == 1 { p = $2; next }
              { while (substr($2, 1, length(p)) != p) p = substr(p, 1, length(p) - 1) }
              END { print p }' "$inos")
ops=$KVT_OUT/fssp-osd-ops
fs_osd_ops "${prefix:-1}" |
    awk 'NR == FNR { ino[$2] = 1; next } { split($2, o, "."); if (o[1] in ino) print }' \
        "$inos" - > "$ops"
direct=$(awk '$3 ~ /ec_direct_read/ && $4 ~ /read/' "$ops" | wc -l)
plain=$(awk '$3 !~ /ec_direct_read/ && $4 ~ /read/' "$ops" | wc -l)
osds=$(awk '$3 ~ /ec_direct_read/ && $4 ~ /read/ { print $1 }' "$ops" | sort -u | wc -l)
echo "reads of the test files: $direct direct on $osds OSDs, $plain through the primary"
[ "$osds" -gt 1 ] || kvt_fail "direct reads on $osds OSDs"
while read -r name ino; do
    n=$(awk -v o="$ino.00000001" '$2 == o && $3 ~ /ec_direct_read/ && $4 ~ /read/ { print $1 }' \
        "$ops" | sort -u | wc -l)
    [ "$n" -ge 2 ] || kvt_fail "$name: object $ino.00000001 was read directly from $n OSDs, not 2"
done < "$inos"
absent=$(awk '$1 == "absent" { print $2 ".00000001" }' "$inos")
n=$(awk -v o="$absent" '$2 == o && $3 !~ /ec_direct_read/ && $4 ~ /read/' "$ops" | wc -l)
[ "$n" = 0 ] || kvt_fail "the absent object $absent was read through the primary $n times"

kvt_vm_run fssp-clean fs-sparse.cmd PHASE=clean POOL=$pool TAG=clean MOPTS=nopoolperm ||
    kvt_fail "removing the files"
# the MDS purges the objects of deleted files; let it finish before the pool goes
t=0
while [ -n "$(rados -p $pool ls 2>/dev/null | head -1)" ] && [ $t -lt 120 ]; do
    sleep 2
    t=$((t + 2))
done

kvt_end
