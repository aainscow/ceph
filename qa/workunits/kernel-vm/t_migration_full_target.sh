#!/usr/bin/env bash
# Writes while only the target of a pool migration is full.
#
# An image's data pool migrates; then its target gets a quota of one object,
# which it is over, so that it alone is full: the pool that the image names
# (the migration's source, which keeps its id) is not.  A write for an
# object that has migrated goes to the target: it must be held while the
# target is full and go on when the quota is lifted, or with abort_on_full
# fail with ENOSPC.  Looking only at the pool the request was made for would
# send it to the full pool.  A write for an object still in the source must
# go on as usual.
#
# Arguments: hold (default) or abort (mapped with abort_on_full); then done
# (default: the quota comes once the migration has finished, so every object
# is in the target; 16 PGs) or mid (one PG with filler objects; recovery,
# which moves the objects, is paused with norecover once about 40% of them
# have moved, and the quota comes then: some of the image's objects are in
# the target, the others in the source, and the PG is still migrating).
#
# The guest (guest/mig-full.cmd) writes each of 16 objects about once a
# second and reads each write back; it shows when its kernel's map flags the
# target full and which requests the kernel holds (debugfs osdc, flag P).
# While the target is full, past a grace of KVT_MIG_GRACE seconds:
#   hold:  no write fails; no request is held for any pool but the target,
#          and some are held for it, with the kernel's "pool N is full or
#          reached quota" naming the target, and stay held without being
#          sent again through two maps that change nothing for them (noscrub
#          set and unset); done: no write ends well;
#          mid: writes to some objects end well (in the source), others are
#          held (in the target), and no object is both
#   abort: every failed write failed with ENOSPC; done: every object's
#          writes fail and none ends well; mid: some objects' writes end
#          well, others fail, and no object both
# and after the quota is lifted every object is written again and reads back
# right.  In mid, which objects had moved is left to the hash order of the
# filler; the test fails if all 16 are on one side.
set -e
: "${KVT_TIMEOUT:=3600}"
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_kernel_has 'DEFINE_CEPH_FEATURE\( *54, *4, *POOL_MIGRATION' ||
    kvt_die "kernel $KVT_SHA cannot follow a pool migration"

mode=${1:-hold} when=${2:-done}
case $mode in
    hold) mopt= ;;
    abort) mopt=,abort_on_full ;;
    *) kvt_die "usage: $0 [hold|abort] [done|mid]" ;;
esac
case $when in
    done) pgs=16 fill=0 ;;
    mid) pgs=1 fill=${KVT_MIG_FILL:-16000} ;;
    *) kvt_die "usage: $0 [hold|abort] [done|mid]" ;;
esac
objs=16
grace=${KVT_MIG_GRACE:-5}
pool=kvt-migf
vm=migf-$mode-$when
console=$KVT_OUT/$vm/console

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
    ceph osd unset norecover > /dev/null 2>&1 || true
    ceph osd unset noscrub > /dev/null 2>&1 || true
    rbd rm --no-progress rbd/$pool > /dev/null 2>&1 || true
    kvt_pool_rm $pool   # the target with its quota, and with it its sources
    mig_undo
}
# target_flag full|free <seconds>: wait for the target's full flag in the
# cluster's map (sets mig_flags and mig_src_flags)
target_flag() {
    local end=$(( $(date +%s) + $2 ))
    while :; do
        eval "$(mig state $pool)"
        case ",$mig_flags," in
            *,full,*) [ "$1" = full ] && return 0 ;;
            *) [ "$1" = free ] && return 0 ;;
        esac
        [ "$(date +%s)" -lt $end ] || return 1
        sleep 2
    done
}
# guest_sees_free <seconds>: the guest's last MF-FULL line lacks the target
guest_sees_free() {
    local end=$(( $(date +%s) + $1 )) last
    while :; do
        last=$(grep -ao 'MF-FULL uptime=[0-9.]* pools[ 0-9-]*' "$console" | tail -1)
        case "${last#*pools} " in *" $tgt "*) ;; *) return 0 ;; esac
        [ "$(date +%s)" -lt $end ] || return 1
        sleep 2
    done
}
trap cleanup EXIT
cleanup

kvt_rbd_pool
mig_prepare
ceph osd pool create $pool $pgs $pgs replicated > /dev/null
ceph osd pool set $pool pg_autoscale_mode off > /dev/null
ceph osd pool application enable $pool rbd > /dev/null
prefix=$(kvt_image rbd $pool 512M $pool)
if [ "$fill" -gt 0 ]; then
    echo "filling $pool with $fill objects of 4 KiB"
    rados -p $pool bench 3600 write -b 4096 -O 4096 -t 32 --max-objects "$fill" \
        --no-cleanup --run-name kvt-fill > /dev/null
fi
ceph config set mon mon_pool_migration_max_pg_ratio 0
kvt_wait_clean

kvt_vm_start $vm mig-full.cmd SPEC=rbd/$pool OPTS="osd_request_timeout=0$mopt" \
    OBJS=$objs MAXT=$(( KVT_TIMEOUT - 300 ))
kvt_vm_wait_mark $vm 'MF-READY' 900 || { kvt_vm_kill $vm; kvt_vm_wait $vm || true; exit 1; }

[ $when = done ] || ceph osd set norecover > /dev/null
echo "migrating: ceph osd pool migrate $pool --pg_num 8"
ceph osd pool migrate $pool --pg_num 8
if [ $when = done ]; then
    mig_wait_done "${KVT_MIG_TIMEOUT:-1800}" || kvt_die "the migration did not finish: $mig_state"
else
    rc=0
    mig pulse $pool 0.4 || rc=$?
    [ $rc = 0 ] || kvt_die "the PG did not stop part way: kvt_mig.py pulse returned $rc (raise KVT_MIG_FILL)"
fi
eval "$(mig state $pool)"
tgt=$mig_id src=$mig_src
echo "source pool $src, target $tgt ($mig_state): a quota of one object on the target"
ceph osd pool set-quota $pool max_objects 1 > /dev/null
target_flag full 300 || kvt_die "the target did not get the full flag from its quota"
case ",$mig_src_flags," in
    *,full,*) kvt_die "the source is full too: nothing to tell apart" ;;
esac
if [ $when = mid ]; then
    eval "$(mig state $pool)"
    [ "$mig_state" = migrating ] || kvt_die "the migration finished before the target was full"
fi
kvt_vm_wait_mark $vm "MF-FULL uptime=[0-9.]+ pools( [0-9]+)* $tgt( |\$)" 300 ||
    kvt_fail "the guest's kernel did not see the target full"
# two maps that change nothing for the held writes
sleep 10
ceph osd set noscrub > /dev/null
sleep 5
ceph osd unset noscrub > /dev/null
sleep "${KVT_MIG_FULL_SECS:-20}"

ceph osd pool set-quota $pool max_objects 0 > /dev/null
target_flag free 300 || kvt_fail "the target stayed full with its quota lifted"
guest_sees_free 300 || kvt_fail "the guest's kernel did not see the target with room again"
if [ $when = mid ]; then
    ceph osd unset norecover > /dev/null
    mig_wait_done "${KVT_MIG_TIMEOUT:-1800}" || kvt_fail "the migration did not finish: $mig_state"
fi
end=$(( $(date +%s) + 300 ))
while :; do
    eval "$(mig full "$console" $tgt "$prefix" $objs "$grace" 2> /dev/null)"
    [ "${full_objs_resumed:-0}" -lt $objs ] && [ "$(date +%s)" -lt $end ] || break
    sleep 5
done
kvt_vm_send $vm stop || true
kvt_vm_wait $vm || kvt_fail "the guest read back wrong data"
grep -aE 'MF-FINAL [0-9]+ (BAD|UNSURE)|is full or reached quota' "$console" | head -10

eval "$(mig full "$console" $tgt "$prefix" $objs "$grace")"
[ "$full_seen" = 1 ] || kvt_fail "the guest never saw the target full"
[ "$full_bad" = 0 ] || kvt_fail "$full_bad writes read back wrong"
[ "$full_objs_resumed" = $objs ] ||
    kvt_fail "only $full_objs_resumed of $objs objects were written once the quota was lifted"
[ "$full_paused_other" = 0 ] ||
    kvt_fail "$full_paused_other requests held for a pool that was not full"
if [ $mode = hold ]; then
    [ "$full_errs" = 0 ] || kvt_fail "$full_errs writes failed; they should have waited"
    [ "$full_paused_tgt" -gt 0 ] || kvt_fail "the kernel held no request for the target"
    [ "$full_paused_resent" = 0 ] ||
        kvt_fail "$full_paused_resent held requests were sent again while the target was full"
    grep -aq "pool $tgt is full or reached quota" "$console" ||
        kvt_fail "the kernel did not say that pool $tgt (the target) is full"
    if [ $when = done ]; then
        [ "$full_objs_ok_in" = 0 ] ||
            kvt_fail "writes to $full_objs_ok_in objects ended well while the target was full"
    else
        [ "$full_objs_ok_in" -gt 0 ] ||
            kvt_fail "no object's writes went on while the target was full: none was in the source"
        [ "$full_objs_held" -gt 0 ] ||
            kvt_fail "every object's writes went on while the target was full: none was in the target"
        [ "$full_objs_paused_ok" = 0 ] ||
            kvt_fail "$full_objs_paused_ok objects were held for the target and written meanwhile"
    fi
else
    [ "$full_err_other" = 0 ] || kvt_fail "$full_err_other writes failed with another error than ENOSPC"
    if [ $when = done ]; then
        [ "$full_objs_err_in" = $objs ] && [ "$full_objs_ok_in" = 0 ] ||
            kvt_fail "while the target was full $full_objs_err_in objects' writes failed and $full_objs_ok_in objects' ended well; all should have failed"
    else
        [ "$full_objs_err_in" -gt 0 ] ||
            kvt_fail "no write failed while the target was full: no object was in the target"
        [ "$full_objs_ok_in" -gt 0 ] ||
            kvt_fail "no object's writes went on while the target was full: none was in the source"
        [ "$full_objs_mixed" = 0 ] ||
            kvt_fail "$full_objs_mixed objects had writes that failed and writes that ended well while the target was full"
    fi
fi

kvt_end
