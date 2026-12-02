#!/usr/bin/env bash
# Requests sent to a cache tier are sent again at the tier's force-resend
# epoch, which the monitors set when the tier's PGs merge (KUnit
# tier_force_resend_test).  libceph had checked only the force-resend epoch
# of the pool a request was made for.
#
# An image on a replicated base pool gets a replicated cache pool of 16 PGs
# as its overlay, in proxy mode: the client sends every request to the
# cache pool, whose OSDs pass it on to the base pool and keep no objects.
# The guest's loop (guest/mig-verify.cmd: 32 objects written, read whole
# and in part and checked, rewritten every round, osd_request_timeout as
# the hang detector) runs while the cache's pg_num goes to 8; the manager
# lowers pgp_num first, so each merge source PG is on its target's OSDs, and
# the PGs merge one by one.  Each step sets the cache pool's force-resend
# epoch and changes no PG's primary.  The OSDs drop a request for a PG that
# starts a new interval or merged away; a client that does not send it
# again leaves it pending until osd_request_timeout ends it.
# KVT_TIER_ROUNDS times (default 2), with a split back to 16 PGs between.
#
# Judged on data and hangs: no read or write error, no wrong data, no
# request in flight for KVT_TIER_STUCK seconds (default 60).  The monitors
# must have moved the cache pool's force-resend epoch and not the base
# pool's.  Whether a request was in flight on a merging PG at such an epoch
# is left to chance (four workers with short pauses through 8 merges, 16
# force-resend epochs, a round): the guest's requests that the cache's OSDs
# saw as retries are counted and printed; with none, the run could not tell
# a kernel without the check from one with it, and says so.  Cache tiering
# is deprecated.
set -e
: "${KVT_TIMEOUT:=3600}"
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_keep_op_history

base=kvt-tfr-base cache=kvt-tfr-cache vm=tfr
rounds=${KVT_TIER_ROUNDS:-2}
stuck=${KVT_TIER_STUCK:-60}

rt_py() { python3 "$KVT_HOME/read_targets.py" "$@"; }

cleanup() {
    kvt_vm_kill_all
    ceph osd tier rm-overlay $base > /dev/null 2>&1 || true
    ceph osd tier rm $base $cache > /dev/null 2>&1 || true
    rbd rm --no-progress rbd/kvt-tfr > /dev/null 2>&1 || true
    kvt_pool_rm $cache
    kvt_pool_rm $base
}
trap cleanup EXIT
cleanup

# pgs_to <n> [flag]: the cache's pg_num to <n>, then wait until pg_num and
# pgp_num are <n> and every PG is active+clean; prints the steps seen
pgs_to() {
    local n=$1 end seen= pg pgp
    shift
    ceph osd pool set $cache pg_num "$n" "$@" > /dev/null
    end=$(( $(date +%s) + ${KVT_TIER_PG_TIMEOUT:-1800} ))
    while :; do
        read -r pg pgp <<< "$(rt_py pool $cache pg_num pg_placement_num | tr '\n' ' ')"
        case " $seen " in *" $pg/$pgp "*) ;; *) seen="$seen $pg/$pgp" ;; esac
        if [ "$pg" = "$n" ] && [ "$pgp" = "$n" ] && kvt_wait_clean 1 2> /dev/null; then
            break
        fi
        if [ "$(date +%s)" -ge $end ] || ! kvt_vm_running $vm; then
            echo "pg_num/pgp_num seen:$seen"
            return 1
        fi
        sleep 2
    done
    echo "pg_num/pgp_num seen:$seen (cache force-resend epoch now $(rt_py pool $cache last_force_op_resend_prenautilus))"
}

kvt_rbd_pool
kvt_rep_pool $base
ceph osd pool create $cache 16 16 replicated > /dev/null
ceph osd pool application enable $cache rbd > /dev/null
for p in $base $cache; do ceph osd pool set $p pg_autoscale_mode off > /dev/null; done
prefix=$(kvt_image rbd kvt-tfr 1G $base)
ceph osd tier add $base $cache > /dev/null
ceph osd tier cache-mode $cache proxy > /dev/null
ceph osd tier set-overlay $base $cache > /dev/null
kvt_wait_clean 900
cid=$(rt_py pool $cache pool)

kvt_vm_start $vm mig-verify.cmd SPEC=rbd/kvt-tfr \
    OPTS="osd_request_timeout=${KVT_TIER_REQ_TIMEOUT:-180}" \
    OBJS=32 WORKERS=4 PAUSE=0.05 REWRITE=1 MAXT=$(( KVT_TIMEOUT - 300 ))
kvt_vm_wait_mark $vm 'MV-READY' 900 || { kvt_vm_kill $vm; kvt_vm_wait $vm || true; exit 1; }
gid=$(sed -n 's/^MV-CLIENT \([0-9]*\).*/\1/p' "$KVT_OUT/$vm/console" | head -1)
cf0=$(rt_py pool $cache last_force_op_resend_prenautilus)
bf0=$(rt_py pool $base last_force_op_resend_prenautilus)
sleep 20

r=1
while [ $r -le "$rounds" ]; do
    echo "round $r: merge: ceph osd pool set $cache pg_num 8"
    pgs_to 8 || { kvt_fail "the merge to 8 PGs did not end"; break; }
    if [ $r -lt "$rounds" ]; then
        echo "round $r: split back to 16 PGs"
        pgs_to 16 --yes-i-really-mean-it || { kvt_fail "the split to 16 PGs did not end"; break; }
    fi
    r=$((r + 1))
done
sleep 30
kvt_vm_send $vm stop || true
kvt_vm_wait $vm || kvt_fail "the guest's loop (wrong data, I/O errors or request timeouts)"
grep -aE 'MV-TOTAL|MV (read|write) error|MV bad' "$KVT_OUT/$vm/console" | head -20
long=$(grep -ao 'MV-STUCK .*' "$KVT_OUT/$vm/console" |
       awk -F'\t' -v ms=$((stuck * 1000)) '$(NF-1) + 0 >= ms' | head -5)
if [ -n "$long" ]; then
    echo "$long"
    kvt_fail "requests in flight for more than ${stuck}s"
fi

cf1=$(rt_py pool $cache last_force_op_resend_prenautilus)
bf1=$(rt_py pool $base last_force_op_resend_prenautilus)
echo "force-resend epochs: cache $cf0 -> $cf1, base $bf0 -> $bf1"
[ "$cf1" -gt "$cf0" ] || kvt_fail "the merges did not move the cache pool's force-resend epoch"
[ "$bf1" = "$bf0" ] || kvt_fail "the base pool's force-resend epoch moved too: the run does not isolate the tier's"
if [ -n "$gid" ]; then
    n=$(rt_py ops "$gid" "^$prefix\\." | awk -v p="$cid." 'index($4, p) == 1 && $5 > 0' | wc -l)
    if [ "$n" -gt 0 ]; then
        echo "client.$gid sent $n requests to the cache pool again (retries in its OSDs' op histories)"
    else
        echo "INCONCLUSIVE: the cache's OSDs saw no retry from client.$gid: no request was in flight" \
             "at a force-resend epoch, and a kernel without the check would have passed as well"
    fi
fi

kvt_end
