#!/usr/bin/env bash
# Reads keep going to replicas and EC shards while their pool migrates, and
# every read returns the right data across the migration's redirects.
#
# An image's data pool migrates under the guest's loop (guest/mig-verify.cmd
# mapped with read_from_replica=balance and osd_request_timeout): each of 32
# objects is read whole (a split read on an optimized EC pool) and one chunk
# of it (a direct read), and rewritten every 4th round, with a pause between
# objects.  Filler objects keep each PG migrating for a while.  Recovery,
# which moves the objects, is held with norecover so that the migration
# stands still for KVT_MIG_HOLD seconds just after it started (its first
# PGs are migrating, none of their objects has moved), and again when the
# PGs migrating then have moved a quarter, a half and three quarters of
# their objects (KVT_MIG_STEPS): the first read of an object that has moved
# since the last hold goes to the source, which redirects it to the target.
# Then the migration runs to the end, and the loop goes on for a while
# against the target.
#
# Argument: rep or ec (16 PGs; half of them start at once, the rest one at
# a time after the first hold), rep1 or ec1 (one PG).  The EC pool is
# optimized 2+1 (KVT_EC_K, KVT_EC_M) with 4 KiB chunks and migrates to a
# replicated pool (--pool_type replicated), on which EC direct reads fail.
#
# Judged on data (every read right, no read error, no request timeout) and
# on the OSDs' op histories, taken after each phase: kvt_mig.py classes each
# op of the guest on the image's objects by what the map it was sent with
# said of its source PG.  While the PG was migrating, OSDs other than its
# primary must have served reads of it (balanced reads on replicas; EC
# direct reads, and split reads served by more than one OSD; a shard serves
# an object once a later write to its PG, here the loop's rewrites, told it
# the object's write committed), with 16 PGs also for PGs whose turn had
# not come; requests must have gone to the source and then to the target
# (redirects); reads must have reached the target; and from an EC source no
# EC direct read may go to the replicated target, and a redirected
# single-chunk direct read must have gone there as a plain read to the
# primary.  Which kind of read meets a redirect first, whether a split
# read's object moves while its sub-reads are out, and whether a read was
# in flight on a replica or shard just as its PG started migrating (and was
# sent again), are left to chance: the pause, the read order that changes
# every round and with 16 PGs the many starts make each likely.  A read
# that was not sent again fails on osd_request_timeout.
set -e
: "${KVT_TIMEOUT:=3600}"
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_kernel_has 'DEFINE_CEPH_FEATURE\( *54, *4, *POOL_MIGRATION' ||
    kvt_die "kernel $KVT_SHA cannot follow a pool migration"

kind=${1:-ec1}
case $kind in
    rep|ec) pgs=16 tpgs=16 ratio=0.5 fill=${KVT_MIG_FILL:-32000} ;;
    rep1|ec1) pgs=1 tpgs=8 ratio=0 fill=${KVT_MIG_FILL:-16000} ;;
    *) kvt_die "usage: $0 rep|ec|rep1|ec1" ;;
esac
k=${KVT_EC_K:-2} m=${KVT_EC_M:-1}
hold=${KVT_MIG_HOLD:-30}
pool=kvt-migr
vm=migr-$kind
ops=$KVT_OUT/$vm.ops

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
    rbd rm --no-progress rbd/$pool > /dev/null 2>&1 || true
    kvt_pool_rm $pool   # the target, and with it its sources
    mig_undo
}
trap cleanup EXIT
cleanup
rm -f "$ops"

kvt_rbd_pool
mig_prepare
case $kind in
    ec*) kvt_ec_pool $pool "$k" "$m" 4096 rbd $pgs ;;
    *) ceph osd pool create $pool $pgs $pgs replicated > /dev/null
       ceph osd pool application enable $pool rbd > /dev/null ;;
esac
ceph osd pool set $pool pg_autoscale_mode off > /dev/null
prefix=$(kvt_image rbd $pool 256M $pool)
echo "filling $pool with $fill objects of 4 KiB"
rados -p $pool bench 3600 write -b 4096 -O 4096 -t 32 --max-objects "$fill" \
    --no-cleanup --run-name kvt-fill > /dev/null
kvt_keep_op_history
ceph config set mon mon_pool_migration_max_pg_ratio $ratio
ceph osd set norecover > /dev/null
kvt_wait_clean
eval "$(mig state $pool)"
src=$mig_id

kvt_vm_start $vm mig-verify.cmd SPEC=rbd/$pool \
    OPTS="read_from_replica=balance,osd_request_timeout=${KVT_MIG_REQ_TIMEOUT:-300}" \
    OBJS=32 WORKERS=4 PAUSE=0.2 REWRITE=4 MAXT=$(( KVT_TIMEOUT - 300 ))
kvt_vm_wait_mark $vm 'MV-READY' 900 || { kvt_vm_kill $vm; kvt_vm_wait $vm || true; exit 1; }
gid=$(grep -ao 'MV-CLIENT [0-9]*' "$KVT_OUT/$vm/console" | head -1 | cut -d' ' -f2)
[ -n "$gid" ] || kvt_die "the guest did not say which client it is"
mig snap "$ops" "$gid" "$prefix"

margs=(--pg_num $tpgs)
case $kind in ec*) margs+=(--pool_type replicated) ;; esac
echo "migrating: ceph osd pool migrate $pool ${margs[*]}"
ceph osd pool migrate $pool "${margs[@]}"
eval "$(mig state $pool)"
[ "$mig_state" = migrating ] || kvt_die "the migration did not start: $mig_state"

kvt_vm_wait_mark $vm "MV-MAP .*pool_migration $src src -?[0-9]+ target [0-9]+ .*migrating_pgs \[[0-9a-f]" 300 ||
    kvt_fail "the guest's kernel did not see the migration start"
echo "hold: PGs $mig_pgs of pool $src migrating, nothing moving, for ${hold}s"
sleep "$hold"
mig snap "$ops" "$gid" "$prefix"

ceph config set mon mon_pool_migration_max_pg_ratio 0
steps=0
for f in ${KVT_MIG_STEPS:-0.25 0.5 0.75}; do
    rc=0
    mig pulse $pool "$f" || rc=$?
    case $rc in
        0) echo "hold: the migrating PGs have moved $f of their objects, for ${hold}s"
           sleep "$hold"
           mig snap "$ops" "$gid" "$prefix"
           steps=$((steps + 1)) ;;
        3) echo "no PG was migrating any more before $f of the objects had moved"
           break ;;
        *) kvt_fail "the migrating PGs did not get $f of their objects moved"
           break ;;
    esac
done
[ $steps -gt 0 ] ||
    kvt_fail "no hold with part of the migrating PGs' objects moved (raise KVT_MIG_FILL)"

ceph osd unset norecover > /dev/null
t0=$(date +%s)
mig_wait_done "${KVT_MIG_TIMEOUT:-3600}" || kvt_fail "the migration did not finish: $mig_state"
echo "the rest of the migration took $(( $(date +%s) - t0 ))s"
sleep "${KVT_MIG_AFTER:-30}"
kvt_vm_send $vm stop || true
kvt_vm_wait $vm || kvt_fail "the guest's loop (wrong data, read errors or request timeouts)"
grep -aE 'MV-(TOTAL|STUCK)|MV (read|write) error|MV bad' "$KVT_OUT/$vm/console" | head -20
mig snap "$ops" "$gid" "$prefix"

eval "$(mig ops "$ops" $src)"
[ "$ops_redirected" -gt 0 ] ||
    kvt_fail "no request went to the source and then to the target: the test saw no redirect"
[ $(( ops_target_direct + ops_target_split + ops_target_replica + ops_target_primary )) -gt 0 ] ||
    kvt_fail "no read went to the target"
[ "$ops_migrating_served" -gt 0 ] ||
    kvt_fail "no OSD but a migrating PG's primary served a read of it"
case $kind in
    ec*)
        [ "$ops_migrating_direct" -gt 0 ] || kvt_fail "no EC direct read of a migrating PG"
        [ "$ops_migrating_splitobjs" -gt 0 ] ||
            kvt_fail "no split read of a migrating PG served by more than one OSD"
        [ "$ops_target_ecdirect" = 0 ] ||
            kvt_fail "$ops_target_ecdirect EC direct reads sent to the replicated target"
        [ "$ops_redir_direct_bad" = 0 ] ||
            kvt_fail "$ops_redir_direct_bad redirected single-chunk direct reads did not go as plain reads to the target's primary"
        if [ $pgs -gt 1 ]; then
            [ "$ops_waiting_direct" -gt 0 ] && [ "$ops_waiting_splitobjs" -gt 0 ] ||
                kvt_fail "no direct read, or no split read served by more than one OSD, of a PG whose turn had not come"
        fi ;;
    rep*)
        [ "$ops_migrating_replica" -gt 0 ] ||
            kvt_fail "no balanced read of a migrating PG on a replica"
        if [ $pgs -gt 1 ]; then
            [ "$ops_waiting_served" -gt 0 ] ||
                kvt_fail "no replica served a read of a PG whose turn had not come"
        fi ;;
esac

kvt_end
