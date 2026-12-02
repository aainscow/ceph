#!/usr/bin/env bash
# PG merges in the pool that a finished migration sends requests to.
#
# An image's data pool migrates to a pool of 32 PGs and the migration ends:
# the image still names the source, which keeps its id and sends every
# request on to the target.  Under the guest's loop (guest/mig-verify.cmd:
# 32 objects written, read whole and in one chunk and checked every round,
# read_from_replica=balance, osd_request_timeout) the target's pg_num goes
# to 16; the monitors lower pgp_num first, so each merge source PG is on
# its merge target's OSDs, and merge step by step.  The OSDs drop requests
# for a PG that merged away; the client must send them again because the
# monitors set the force-resend epoch of the pool the requests go to (the
# target), not of the pool they were made for.  Before the fix such a
# request stayed pending for good (13 to 14 minutes until a later change, on
# the rig).  KVT_MIG_MERGE_ROUNDS times (default 1), with a split back to
# 32 PGs in between.
#
# Judged on data and on hangs: no read or write error (a request that is not
# sent again ends on osd_request_timeout), no wrong data, and no request in
# flight for KVT_MIG_STUCK seconds (default 60) in the guest's debugfs osdc
# (MV-STUCK lines, which show its PG and attempts).  Whether a request was
# in flight on a merge source just as it merged is left to chance: four
# workers read and write without stopping through 16 merges per round.
set -e
: "${KVT_TIMEOUT:=3600}"
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_kernel_has 'DEFINE_CEPH_FEATURE\( *54, *4, *POOL_MIGRATION' ||
    kvt_die "kernel $KVT_SHA cannot follow a pool migration"

pool=kvt-migm
vm=migm
rounds=${KVT_MIG_MERGE_ROUNDS:-1}
stuck=${KVT_MIG_STUCK:-60}

mig() { python3 "$KVT_HOME/kvt_mig.py" "$@"; }

# Pool migration is experimental and needs require_min_compat_client
# pool_migration; mig_undo puts back what mig_prepare changed.
exp_opt=enable_experimental_unrecoverable_data_corrupting_features
exp_old= exp_set= req_set=
mig_prepare() {
    local f
    f=$(ceph config get mon $exp_opt)
    case ",${f//[ ;=]/,}," in
        *,poolmigration,*|*,\*,*) ;;
        *) ceph config set mon $exp_opt "${f:+$f,}poolmigration"
           exp_old=$f exp_set=1 ;;
    esac
    # newer monitors take the feature by name, older ones want the release
    if ! ceph osd dump | grep -q '^flags .*require_pool_migration'; then
        ceph osd set-require-min-compat-client pool_migration > /dev/null 2>&1 ||
            ceph osd set-require-min-compat-client pool_migration --yes-i-really-mean-it > /dev/null 2>&1 ||
            ceph osd set-require-min-compat-client vampire --yes-i-really-mean-it > /dev/null
        req_set=1
    fi
}
mig_undo() {
    if [ -n "$exp_set" ] && [ -n "$exp_old" ]; then
        ceph config set mon $exp_opt "$exp_old" || true
    elif [ -n "$exp_set" ]; then
        ceph config rm mon $exp_opt || true
    fi
    [ -z "$req_set" ] ||
        ceph osd unset-require-min-compat-client pool_migration > /dev/null 2>&1 || true
    ceph config rm mon mon_pool_migration_max_pg_ratio || true
}
mig_wait_done() {   # <seconds>
    local end=$(( $(date +%s) + $1 ))
    while :; do
        eval "$(mig state $pool)"
        [ "$mig_state" = migrating ] || break
        [ "$(date +%s)" -lt $end ] || return 1
        sleep 2
    done
    [ "$mig_state" = done ]
}
cleanup() {
    kvt_vm_kill_all
    rbd rm --no-progress rbd/$pool > /dev/null 2>&1 || true
    kvt_pool_rm $pool   # the target, and with it its source
    mig_undo
}
# pgs_to <n> <seconds>: set the target's pg_num and wait until pg_num and
# pgp_num are there and every PG is active+clean; prints the steps seen
pgs_to() {
    local end=$(( $(date +%s) + $2 )) seen=
    ceph osd pool set $pool pg_num "$1" > /dev/null
    while :; do
        eval "$(mig state $pool)"
        case " $seen " in *" $mig_pg_num/$mig_pgp_num "*) ;; *) seen="$seen $mig_pg_num/$mig_pgp_num" ;; esac
        if [ "$mig_pg_num" = "$1" ] && [ "$mig_pgp_num" = "$1" ] &&
           kvt_wait_clean 1 2> /dev/null; then
            break
        fi
        if [ "$(date +%s)" -ge $end ] || ! kvt_vm_running $vm; then
            echo "pg_num/pgp_num seen:$seen"
            return 1
        fi
        sleep 2
    done
    echo "pg_num/pgp_num seen:$seen (force resend epoch now $mig_resend)"
}
trap cleanup EXIT
cleanup

kvt_rbd_pool
mig_prepare
ceph osd pool create $pool 16 16 replicated > /dev/null
ceph osd pool set $pool pg_autoscale_mode off > /dev/null
ceph osd pool application enable $pool rbd > /dev/null
prefix=$(kvt_image rbd $pool 256M $pool)
ceph config set mon mon_pool_migration_max_pg_ratio 0.25
kvt_wait_clean
echo "migrating: ceph osd pool migrate $pool --pg_num 32"
ceph osd pool migrate $pool --pg_num 32
mig_wait_done "${KVT_MIG_TIMEOUT:-1800}" || kvt_die "the migration did not finish: $mig_state"
echo "migrated: source pool $mig_src, target $mig_id with $mig_pg_num PGs, flags $mig_flags"
ceph osd pool set $pool pg_autoscale_mode off > /dev/null
case ",$mig_flags," in
    *,nopgchange,*) ceph osd pool set $pool nopgchange false > /dev/null ;;
esac
kvt_wait_clean 900

kvt_vm_start $vm mig-verify.cmd SPEC=rbd/$pool \
    OPTS="read_from_replica=balance,osd_request_timeout=${KVT_MIG_REQ_TIMEOUT:-180}" \
    OBJS=32 WORKERS=4 PAUSE=0.05 REWRITE=1 MAXT=$(( KVT_TIMEOUT - 300 ))
kvt_vm_wait_mark $vm 'MV-READY' 900 || { kvt_vm_kill $vm; kvt_vm_wait $vm || true; exit 1; }
sleep 20

r=1
while [ $r -le "$rounds" ]; do
    echo "round $r: merge: ceph osd pool set $pool pg_num 16"
    pgs_to 16 "${KVT_MIG_MERGE_TIMEOUT:-1800}" || { kvt_fail "the merge to 16 PGs did not end"; break; }
    if [ $r -lt "$rounds" ]; then
        echo "round $r: split back to 32 PGs"
        pgs_to 32 "${KVT_MIG_MERGE_TIMEOUT:-1800}" || { kvt_fail "the split to 32 PGs did not end"; break; }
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

kvt_end
