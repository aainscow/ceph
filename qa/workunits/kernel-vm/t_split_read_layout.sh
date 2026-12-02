#!/usr/bin/env bash
# A split read sends each sub-read to the shard of its chunks and puts the
# data together in chunk order, whatever shard the read starts on; and it
# returns the bytes up to the end of an object that ends inside it, as the
# primary would (KUnit split_read_shard_order_test,
# split_read_short_object_test).
#
# Shard order: an image on an optimized EC 4+2 pool with 4 KiB chunks gets
# 64 KiB of random data in object 1.  O_DIRECT reads of 4608~8192 (chunks
# 1-3), 12800~8192 (chunk 3, then 4 and 5 on shards 0 and 1 of the next
# stripe) and 8192~20480 (chunks 2-6: shard 2 has two) must return the
# data; the kernel's dynamic debug lines must show one split read with one
# sub-read per data shard touched, on that shard, with its bytes, in chunk
# order, completed with the read's length.  The OSDs' op histories must
# show, for each read, a served sub-read (ec_direct_read, with
# get-internal-versions-v2) on the OSD of each of those shards and of no
# other shard, and no plain read of the range on the primary beyond the
# reads the guest saw go there (shard 0's sub-read lands on the primary's
# OSD too: the flag tells them apart).
#
# Short objects: on a 2+1 pool, objects of 5120, 8192, 8704, 4096 and 512
# bytes (ending inside chunk 1, at its end, inside chunk 2, at the start of
# chunk 1, before the read) are read at 512~12288 into a buffer that holds
# 0xa5.  krbd zero-fills after a short result, so the data must be the
# object's up to its end and zeros after it; a result too long would leave
# 0xa5, one too short zeros where the data was.  The split read must have
# completed with exactly the bytes below the end of the object, each shard
# sending its part, and both shards' OSDs must have served a sub-read.
#
# Between the guest's writes and its reads the host writes filler to every
# PG, so that the shards serve the objects; a read that still goes to the
# primary is read again after more filler, three times at most.
set -e
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_need_direct_reads
kvt_keep_op_history

pa=kvt-srl42 pb=kvt-srl21 vm=srl
cleanup() {
    kvt_vm_kill_all
    rbd rm --no-progress rbd/kvt-srl-a > /dev/null 2>&1 || true
    rbd rm --no-progress rbd/kvt-srl-b > /dev/null 2>&1 || true
    kvt_pool_rm $pa
    kvt_pool_rm $pb
}
trap cleanup EXIT
cleanup

# srl_ops <object regex>: the client ops on matching objects that each OSD
# remembers, one per line: "<osd> <client> <pgid> <object> <flags> <ops>
# served|bounced", blanks in <ops> as "_".  kvt_osd_ops without the PG's
# shard and the client.
srl_ops() {
    local osd
    for osd in $(ceph osd ls); do
        ceph tell "osd.$osd" dump_historic_ops 2>/dev/null |
        python3 -c '
import json, re, sys
osd, want = sys.argv[1], re.compile(sys.argv[2])
desc = re.compile(r"^osd_op\((client\.\d+)\.\d+:\d+ (\S+) (\S+) (\[.*\]) "
                  r"snapc \S+(?: RETRY=\d+)? (\S+) e\d+\)$")
for op in json.load(sys.stdin).get("ops", []):
    m = desc.match(op.get("description", ""))
    if not m:
        continue
    h = m.group(3).split(":")
    name = h[4] if len(h) > 5 else m.group(3)
    if not want.search(name):
        continue
    ev = [e.get("event") for e in op.get("type_data", {}).get("events", [])]
    print(osd, m.group(1), m.group(2), name, m.group(5),
          m.group(4).replace(" ", "_"), "served" if "started" in ev else "bounced")
' "$osd" "$1" || kvt_log "no op history from osd.$osd"
    done
}

acting_of() {   # <pool> <object>: the acting set, in shard order
    ceph osd map "$1" "$2" -f json |
        python3 -c 'import json, sys; print(" ".join(str(o) for o in json.load(sys.stdin)["acting"]))'
}

# check_ops <label> <pool> <object> <off>~[<len>] <shard>...: the client's
# served sub-reads of <object> whose read starts so (the OSD may show the
# length cut at the object's end) are on exactly those shards, each on its
# OSD; its plain reads of it are no more than the guest's reads that went
# to the primary
check_ops() {
    local label=$1 pool=$2 obj=$3 rd="^\\[read_$4[^],]*" got shards want prim plain s o
    local -a act
    shift 4
    read -r -a act <<< "$(acting_of "$pool" "$obj")"
    want=$(printf '%s\n' "$@" | sort -n | tr '\n' ' ')
    got=$(R="$rd,get-internal-versions-v2\\]\$" awk -v c="client.$gid" -v o="$obj" '
        $2 == c && $4 == o && $5 ~ /ec_direct_read/ && $6 ~ ENVIRON["R"] && $7 == "served" {
            s = $3; sub(/.*s/, "", s); print s, $1 }' "$ops" | sort -u)
    shards=$(echo "$got" | awk 'NF { print $1 }' | sort -nu | tr '\n' ' ')
    echo "$label: acting [${act[*]}]; served sub-reads (shard osd): $(echo "$got" | tr '\n' ';')"
    [ "$shards" = "$want" ] || kvt_fail "$label: sub-reads served on shards '$shards', want '$want'"
    while read -r s o; do
        [ -n "$s" ] || continue
        [ "$o" = "${act[$s]}" ] || kvt_fail "$label: shard $s's sub-read was served by osd.$o, not osd.${act[$s]}"
    done <<< "$got"
    prim=$(sed -n "s/.*KVT-MARK SRL-PRIMARY $label \([0-9]*\).*/\1/p" "$KVT_OUT/$vm/console" | tail -1)
    plain=$(R="$rd\\]\$" awk -v c="client.$gid" -v o="$obj" '
        $2 == c && $4 == o && $5 !~ /ec_direct_read/ && $6 ~ ENVIRON["R"]' "$ops" | wc -l)
    [ "$plain" -le "${prim:-0}" ] ||
        kvt_fail "$label: $plain plain reads of it on the primary, but only ${prim:-0} went there in the guest"
}

kvt_rbd_pool
kvt_ec_pool $pa 4 2
kvt_ec_pool $pb 2 1
a=$(kvt_image rbd kvt-srl-a 2G $pa)
b=$(kvt_image rbd kvt-srl-b 2G $pb)
kvt_wait_clean

kvt_vm_start $vm split-layout.cmd SPEC_A=rbd/kvt-srl-a SPEC_B=rbd/kvt-srl-b \
    OPTS=read_from_replica=balance
if kvt_vm_wait_mark $vm 'KVT-MARK SRL-WRITTEN' 900; then
    kvt_settle $pa
    kvt_settle $pb
    kvt_vm_send $vm go
fi
kvt_vm_wait $vm || kvt_fail "the guest's reads (data, or what the split reads did)"
grep -aE '^SRL ' "$KVT_OUT/$vm/console" || true
client() { sed -n "s/.*KVT-MARK SRL-CLIENT $1 \([0-9]*\).*/\1/p" "$KVT_OUT/$vm/console" | head -1; }
gid_a=$(client A) gid_b=$(client B)
[ -n "$gid_a" ] && [ -n "$gid_b" ] || { echo "FAIL: no client ids from the guest"; exit 1; }

ops=$KVT_OUT/$vm/osd-ops
srl_ops "^($a|$b)\." > "$ops"
oa=$a.0000000000000001
gid=$gid_a
check_ops "A 1 4608~8192" $pa $oa 4608~8192 1 2 3
check_ops "A 1 12800~8192" $pa $oa 12800~8192 3 0 1
check_ops "A 1 8192~20480" $pa $oa 8192~20480 2 3 0 1
gid=$gid_b
for n in 1 3 5 7 9; do
    check_ops "B $n 512~12288" $pb "$(printf '%s.%016x' "$b" $n)" 512~ 0 1
done

kvt_end
