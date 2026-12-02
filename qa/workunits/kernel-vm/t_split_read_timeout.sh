#!/usr/bin/env bash
# A split read whose sub-reads time out under osd_request_timeout fails
# with ETIMEDOUT, as the read sent whole would, and is not sent on to the
# primary (KUnit split_read_timeout_test, and the timeout arm of
# split_read_abort_test in part4.md).  A kernel from before the split's
# abort_err sends it to the primary, which answers it.
#
# An image on an optimized EC 4+2 pool with 4 KiB chunks is mapped with
# read_from_replica=balance and osd_request_timeout=KVT_SPLIT_TIMEOUT (20 s).
# The guest (guest/split-timeout.cmd) writes 64 KiB into an object, the
# host writes filler, and the guest makes sure a read of chunks 1-2 of it
# completes as a split read.  Then this node is cut off from OSDs of the
# object's data shards (kvt_osd_cut), the primary staying reachable, and the
# guest reads 4096~8192 (chunks 1-2: one sub-read each on shards 1 and 2):
#   all  shards 1 and 2 cut: every sub-read times out (the KUnit case)
#   one  shard 1 cut: shard 2's sub-read completes, shard 1's times out
# The read must fail with "Connection timed out" T to T+30 s after it
# started, the dynamic debug lines must show one split read over 2 shards
# that did not go on to the primary, with -ETIMEDOUT for each cut sub-read,
# the kernel log "tid N on osdM timeout" for each cut OSD, and debugfs osdc
# nothing left of the read.  After the cut is mended the image is mapped
# again (a new client: the old one's sessions to the cut OSDs may wait on
# TCP retransmission for longer than T) and the range must read back right.
# The OSDs' op histories must show no read of the range whole from the
# timed-out client, and in "one" shard 2's sub-read served.  The guest's
# kernel must log no report (KASAN, lockdep, WARN).
set -e
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_need_direct_reads
kvt_keep_op_history

pool=kvt-srt
t=${KVT_SPLIT_TIMEOUT:-20}
cleanup() {
    kvt_vm_kill_all
    kvt_osd_mend_all
    rbd rm --no-progress rbd/kvt-srt > /dev/null 2>&1 || true
    kvt_pool_rm $pool
}
trap cleanup EXIT
cleanup
for o in $(ceph osd ls); do kvt_osd_mend "$o"; done

kvt_rbd_pool
kvt_ec_pool $pool 4 2
prefix=$(kvt_image rbd kvt-srt 2G $pool)
kvt_wait_clean

# arm <name> <object number> <shard to cut>...
arm() {
    local name=$1 n=$2 vm=srt-$1 obj osds= o s gid ops plain
    local -a act
    shift 2
    obj=$(printf '%s.%016x' "$prefix" "$n")
    read -r -a act <<< "$(ceph osd map $pool "$obj" -f json |
        python3 -c 'import json, sys; print(" ".join(str(o) for o in json.load(sys.stdin)["acting"]))')"
    for s; do
        osds="$osds ${act[$s]}"
    done
    echo "== $name: $obj, acting [${act[*]}]; shard(s) $* on osd$osds cut"
    kvt_vm_start $vm split-timeout.cmd SPEC=rbd/kvt-srt PREFIX="$prefix" OBJN="$n" T="$t" \
        OPTS="read_from_replica=balance,osd_request_timeout=$t"
    if ! kvt_vm_wait_mark $vm 'KVT-MARK ST-WRITTEN' 900; then
        kvt_vm_wait $vm || true
        kvt_fail "$name: the guest did not write"
        return 0
    fi
    kvt_settle $pool
    kvt_vm_send $vm go
    if ! kvt_vm_wait_mark $vm 'KVT-MARK ST-WARM' 900; then
        kvt_vm_wait $vm || true
        kvt_fail "$name: no warm-up read"
        return 0
    fi
    for o in $osds; do
        kvt_osd_cut "$o"
    done
    kvt_vm_send $vm "cut$osds"
    kvt_vm_wait_mark $vm 'KVT-MARK ST-READ ' $((t + 600)) || kvt_fail "$name: the read did not end"
    kvt_osd_mend_all
    kvt_vm_send $vm mended || true
    kvt_vm_wait $vm || kvt_fail "$name: the guest's checks or its kernel log"
    grep -aE '^ST |KVT-MARK ST-READ' "$KVT_OUT/$vm/console" || true

    gid=$(sed -n 's/.*KVT-MARK ST-CLIENT \([0-9]*\).*/\1/p' "$KVT_OUT/$vm/console" | head -1)
    [ -n "$gid" ] || { kvt_fail "$name: no client id from the guest"; return 0; }
    ops=$KVT_OUT/$vm/osd-ops
    python3 "$KVT_HOME/read_targets.py" ops "$gid" "^$obj\$" > "$ops" || true
    echo "$name: client.$gid's ops of 4096~8192 (osd tid object pgid retry flags ops):"
    grep -F 'read_4096~8192' "$ops" || true
    plain=$(awk '$6 !~ /ec_direct_read/ && $7 == "[read_4096~8192]"' "$ops" | wc -l)
    [ "$plain" = 0 ] || kvt_fail "$name: client.$gid's read of 4096~8192 went whole to an OSD ($plain times)"
    for s in 1 2; do
        case " $* " in *" $s "*) continue ;; esac
        awk -v o="${act[$s]}" '$1 == o && $6 ~ /ec_direct_read/ &&
            $7 == "[read_4096~8192,get-internal-versions-v2]"' "$ops" | grep -q . ||
            kvt_fail "$name: no sub-read of shard $s on osd.${act[$s]}, which was not cut"
    done
}

arm all 1 1 2
arm one 2 1

kvt_end
