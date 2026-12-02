#!/usr/bin/env bash
# A reader killed in the middle of a CephFS split read leaves nothing in
# flight, and the replies to its cancelled sub-reads that come in later do
# no harm.
#
# A file on an optimized EC data pool (2+1, 16 KiB chunks) is read with
# O_DIRECT from 4 KiB in over K+1 chunks under read_from_replica=balance: a
# split read with one sub-read for each data shard.  The guest makes sure the
# read completes as a split read, which also opens its sessions to the
# shards' OSDs (osd_idle_ttl keeps them open).  Then the host holds the OSD
# of shard 1, or of every data shard, in one of two ways:
#   cut    kvt_osd_cut: this node drops the packets to the OSD while the map
#          says it is up.  The sub-read sits in the node's TCP send queue,
#          and is delivered when the cut is mended.
#   delay  osd_debug_inject_dispatch_delay_probability 1 and _duration
#          KVT_CANCEL_DELAY (10 s) on the OSD: it sleeps in its dispatch of
#          every message (nodown set meanwhile, against heartbeat trouble).
# The guest reads again in the background and shows, from debugfs osdc, the
# read counted and the held sub-reads listed; then it kills the reader with
# SIGKILL, which cancels the read in ceph_osdc_wait_request().  The reader
# must be gone at once and osdc must say REQUESTS 0.  Then the host releases
# the OSDs: they serve the cancelled sub-reads, the guest must drop the
# replies as replies to unknown tids (dynamic debug in get_reply()), and the
# OSDs' op histories must show the sub-reads served.  The guest reads the
# file again, unmounts, and the run fails on any kernel report (KASAN, for a
# completion that uses the freed read; lockdep; refcount; WARN) and on any
# unreferenced libceph or ceph object that kmemleak finds.
# One guest per mount (plain, sparseread), hold (cut, delay) and set of
# held OSDs (shard 1 only: split_read_cancel_test and
# split_read_sparse_cancel_test; every data shard:
# split_read_cancel_release_test).
set -e
: "${KVT_TIMEOUT:=1800}"
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_keep_op_history

k=${KVT_EC_K:-2} m=${KVT_EC_M:-1}
pool=kvt-fscan
delay=${KVT_CANCEL_DELAY:-10}
late=${KVT_CANCEL_LATE:-300}
modes=${KVT_CANCEL_MODES:-plain sparse}
holds=${KVT_CANCEL_HOLDS:-cut delay}
KVT_APPEND="${KVT_APPEND:+$KVT_APPEND }kmemleak=on"
fs=$(kvt_fs)
held= held_how=

release() {
    local o
    for o in $held; do
        if [ "$held_how" = cut ]; then
            kvt_osd_mend "$o"
        else
            ceph tell "osd.$o" injectargs --osd_debug_inject_dispatch_delay_probability=0 \
                --osd_debug_inject_dispatch_delay_duration=0.1 > /dev/null 2>&1 || true
        fi
    done
    held= held_how=
}
cleanup() {
    local o
    kvt_vm_kill_all
    release
    for o in $(ceph osd ls); do
        kvt_osd_mend "$o"
    done
    ceph tell 'osd.*' injectargs --osd_debug_inject_dispatch_delay_probability=0 \
        --osd_debug_inject_dispatch_delay_duration=0.1 > /dev/null 2>&1 || true
    ceph osd unset nodown > /dev/null 2>&1 || true
    kvt_fs_pool_rm $pool
}
trap cleanup EXIT
cleanup

hold() {    # hold <cut|delay> <osd>...
    local how=$1 o
    shift
    held="$*" held_how=$how
    for o in "$@"; do
        if [ "$how" = cut ]; then
            kvt_osd_cut "$o"
        else
            ceph tell "osd.$o" injectargs --osd_debug_inject_dispatch_delay_duration="$delay" \
                --osd_debug_inject_dispatch_delay_probability=1 > /dev/null
        fi
    done
}

# fs_osd_ops <object prefix> <osd>...: kvt_osd_ops of those OSDs, with "?"
# allowed in the flags: the OSD prints flag bits it has no name for as "???",
# and split sub-reads carry two of them (FAIL_ON_EAGAIN, FORCE_OSD), so
# kvt_osd_ops does not see split reads.  Not while an OSD is cut: its "ceph
# tell" would hang.
fs_osd_ops() {
    local prefix=$1 osd
    shift
    for osd in "$@"; do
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

# direct_reads <ops file> <osd>: the direct reads of $obj that osd.<osd> served
direct_reads() {
    awk -v o="$2" -v obj="$obj" '$1 == o && $2 == obj && $3 ~ /ec_direct_read/ && $4 ~ /read/' \
        "$1" | wc -l
}

round_abort() {     # round_abort <vm> <reason>
    kvt_fail "$1: $2"
    release
    ceph osd unset nodown > /dev/null 2>&1 || true
    kvt_vm_kill "$1"
    kvt_vm_wait "$1" > /dev/null 2>&1 || true
    grep -E '^FSCAN|KVT-MARK' "$KVT_OUT/$1/console" | tail -20 || true
}

# round <plain|sparse> <cut|delay> <one|all>
round() {
    local vm=fscan-$1-$2-$3 osds mopts nexp d o n0 n1 late_line reset
    if [ "$3" = one ]; then
        osds=${acting[1]}
    else
        osds="${acting[*]:0:$k}"
    fi
    nexp=$((1 + $(echo $osds | wc -w)))
    # A sub-read for a cut OSD must go out on a session the warm-up opened:
    # on a new one it would wait for the connection and never be sent.
    mopts=nopoolperm,read_from_replica=balance,osd_idle_ttl=3600
    if [ "$1" = sparse ]; then
        mopts=$mopts,sparseread
    fi
    d=$KVT_OUT/$vm
    echo "== $vm: $2 osd $osds"
    if [ "$2" = delay ]; then
        ceph osd set nodown > /dev/null
    fi
    kvt_vm_start "$vm" fs-cancel.cmd PHASE=round POOL=$pool TAG="$vm" MOPTS="$mopts" \
        K="$k" OBJ="$obj" NEXP="$nexp" LATE="$late"
    kvt_vm_wait_mark "$vm" 'KVT-MARK FSCAN-WARM' 900 ||
        { round_abort "$vm" "no warm-up read"; return 0; }
    fs_osd_ops "$obj" $osds > "$d/ops-before"
    hold "$2" $osds
    kvt_vm_send "$vm" "go $osds"
    kvt_vm_wait_mark "$vm" 'KVT-MARK FSCAN-OUT ' 300 ||
        { round_abort "$vm" "the held read did not show"; return 0; }
    sed -n 's/.*KVT-MARK \(FSCAN-OSDC .*\)/\1/p; s/.*KVT-MARK \(FSCAN-OUT .*\)/\1/p' "$d/console"
    grep -q 'KVT-MARK FSCAN-OUT ok=1 ' "$d/console" ||
        kvt_fail "$vm: osdc did not show the read with one sub-read on each of osd $osds"
    kvt_vm_send "$vm" kill
    kvt_vm_wait_mark "$vm" 'KVT-MARK FSCAN-KILLED ' 300 ||
        { round_abort "$vm" "the guest did not report the kill"; return 0; }
    release
    kvt_vm_send "$vm" released
    kvt_vm_wait_mark "$vm" 'KVT-MARK FSCAN-LATE ' $((late + 300)) ||
        { round_abort "$vm" "the guest did not report the late replies"; return 0; }
    if [ "$2" = delay ]; then
        ceph osd unset nodown > /dev/null
    fi
    late_line=$(sed -n 's/.*KVT-MARK FSCAN-LATE \(.*\)/\1/p' "$d/console" | head -1)
    reset=$(echo "$late_line" | sed -n 's/.*reset=\([0-9]*\).*/\1/p')
    echo "late replies: $late_line"
    fs_osd_ops "$obj" $osds > "$d/ops-after"
    if ! grep -q 'KVT-MARK FSCAN-OUT ok=1 ' "$d/console"; then
        :   # nothing was held
    elif [ "${reset:-0}" != 0 ]; then
        echo "$vm: the guest reset its session to a held OSD; its replies had nowhere to go"
    else
        for o in $osds; do
            n0=$(direct_reads "$d/ops-before" "$o")
            n1=$(direct_reads "$d/ops-after" "$o")
            [ "$n1" -gt "$n0" ] ||
                kvt_fail "$vm: osd.$o served no direct read of $obj after the release ($n0 before, $n1 after)"
        done
    fi
    kvt_vm_send "$vm" verify
    kvt_vm_wait "$vm" || kvt_fail "$vm: the guest's checks or its kernel log"
    grep -E '^FSCAN' "$d/console" || true
}

kvt_fs_ec_pool $pool "$k" "$m" 16384
kvt_wait_clean

kvt_vm_start fscan-setup fs-cancel.cmd PHASE=setup POOL=$pool TAG=setup K="$k" MOPTS=nopoolperm
kvt_vm_wait_mark fscan-setup 'KVT-MARK FSCAN-WRITTEN' 900 ||
    { kvt_vm_wait fscan-setup || true; echo "FAIL: the file was not written"; exit 1; }
# The MDS writes a new file's backtrace to its first object when the journal
# segment is flushed: a write that the shards would not serve reads after.
ceph tell "mds.$fs:0" flush journal > /dev/null 2>&1 ||
    kvt_log "could not flush the journal of mds.$fs:0"
kvt_vm_send fscan-setup settle
kvt_vm_wait fscan-setup || { echo "FAIL: writing the file"; exit 1; }
ino=$(sed -n 's/.*KVT-MARK FSCAN-INO \([0-9a-f]*\).*/\1/p' "$KVT_OUT/fscan-setup/console" | head -1)
[ -n "$ino" ] || { echo "FAIL: no inode number from the guest"; exit 1; }
obj=$ino.00000000
read -r -a acting < <(ceph osd map $pool "$obj" -f json |
    python3 -c 'import json, sys; print(" ".join(str(o) for o in json.load(sys.stdin)["acting"]))')
echo "$obj: acting ${acting[*]}"
[ "${#acting[@]}" -ge "$k" ] || { echo "FAIL: no acting set for $obj"; exit 1; }
for o in "${acting[@]:0:$k}"; do
    [ "$o" -ge 0 ] && [ "$o" -lt 2147483647 ] || { echo "FAIL: shard without an OSD"; exit 1; }
done

for mode in $modes; do
    for how in $holds; do
        for which in one all; do
            round "$mode" "$how" "$which"
        done
    done
done

kvt_vm_run fscan-clean fs-cancel.cmd PHASE=clean POOL=$pool TAG=clean MOPTS=nopoolperm ||
    kvt_fail "removing the file"
# the MDS purges the objects of deleted files; let it finish before the pool goes
t=0
while [ -n "$(rados -p $pool ls 2>/dev/null | head -1)" ] && [ $t -lt 120 ]; do
    sleep 2
    t=$((t + 2))
done

kvt_end
