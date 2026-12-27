#!/usr/bin/env bash
# Watch, notify and exclusive lock of a kernel RBD client across a pool
# migration.
#
# The guest (guest/mig-watch.cmd) maps an image and checks and rewrites its
# blocks in a loop while a librbd client on this node (kvt_mig.py writer)
# writes other objects of the image, so that the exclusive lock moves back
# and forth through notifies in both directions.  A pool of the image
# migrates; filler objects keep it migrating for a while, and recovery,
# which moves the objects, is held with norecover twice: just after the
# migration started (every PG of the pool is migrating, nothing has moved)
# and when a PG has moved about half of its objects.  A hold ends early
# if it keeps the exclusive lock from moving (see resize in watch.sh).
# Before the migration, in both holds, every 8 s while the rest of it runs
# (at most 5 times) and twice after it, the host:
#   - resizes the image (rbd resize): the guest's kernel must see the new
#     size, which it learns from the notify to the header's watchers;
#   - sends a header update notify to the header (kvt_mig.py notify): the
#     kernel's watch must ack it;
#   - checks that rbd status lists the kernel client as a watcher.
# The guest's data must be right throughout, and so must the writer's.
#
# Argument (the rig's t-linger.sh L01-L05):
#   meta       the image's header and data are in the pool that migrates
#              (replicated): the watched object itself moves.  At the end
#              the kernel's watch must be registered again and sent to the
#              target (debugfs osdc: register_gen up, its PG in the target
#              pool, on that PG's primary).
#   meta-ec    the same with the image's data in an optimized EC pool that
#              does not migrate, mapped with read_from_replica=balance
#   meta-churn as meta, with the lock changing hands many times a second
#              (the guest also writes one block over and over, the writer
#              pauses 50 ms between its rounds), so that the kernel has a
#              lock or unlock call, a write to the header, under way when
#              the migration ends.  The source's PGs are inactive from the
#              epoch that ends it to the next: a later write to the header
#              (the watch, registered with the target) must not overtake
#              one that waits at the source.  An OSD run with
#              osd_debug_op_order, as vstart and teuthology run them,
#              aborts on that ("out of order op").
#   meta-resend
#              as meta-churn, from 32 PGs to 16.  Ceph main of December
#              2026 then forces a resend (the pools' last_force_op_resend)
#              in most epochs of the migration, not only its first and
#              last: the kernel sends its requests and its watch again
#              each time, so a run has the window of meta-churn many times
#              over.  How often the watch was registered again is printed,
#              not checked: a Ceph that forces no resends registers it
#              once or twice.
#   data-ec    the header stays in pool rbd; the data pool migrates from
#              optimized EC 2+1 to optimized EC 4+2
#   data-rep   the data pool migrates from replicated to optimized EC 2+1
#   data-split as data-rep, the target made with
#              osd_pool_default_flag_ec_optimizations, which gives it the
#              split_reads flag: after the migration the kernel must make EC
#              direct or split reads on it (the OSDs' op histories)
# In the data modes the watch must stay on pool rbd, on its PG's primary.
# The guest maps without "exclusive", so it hands the lock over when asked.
set -e
: "${KVT_TIMEOUT:=3600}"
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_kernel_has 'DEFINE_CEPH_FEATURE\( *54, *4, *POOL_MIGRATION' ||
    kvt_die "kernel $KVT_SHA cannot follow a pool migration"

kind=${1:-meta}
pool=kvt-migw
dpool=kvt-migw-d
vm=migw-$kind
console=$KVT_OUT/$vm/console
stop=$KVT_OUT/$vm.writer-stop
ops=$KVT_OUT/$vm.ops
fill=${KVT_MIG_FILL:-8000}
opts=osd_request_timeout=${KVT_MIG_REQ_TIMEOUT:-300}
margs=(--pg_num 16)
churn=0 pause=0.5 pgs=8
case $kind in
    meta) spec=$pool/$pool ;;
    meta-churn) spec=$pool/$pool churn=1 pause=0.05 ;;
    meta-resend) spec=$pool/$pool churn=1 pause=0.05 pgs=32 ;;
    meta-ec) spec=$pool/$pool opts=$opts,read_from_replica=balance ;;
    data-ec) spec=rbd/$pool opts=$opts,read_from_replica=balance tk=4 tm=2
             margs+=(--pool_type erasure --erasure_code_profile kvt-$pool-t --enable_ec_optimizations) ;;
    data-rep) spec=rbd/$pool opts=$opts,read_from_replica=balance tk=2 tm=1
              margs+=(--pool_type erasure --erasure_code_profile kvt-$pool-t --enable_ec_optimizations) ;;
    data-split) spec=rbd/$pool opts=$opts,read_from_replica=balance tk=2 tm=1
                margs+=(--pool_type erasure --erasure_code_profile kvt-$pool-t --yes-i-really-mean-it) ;;
    *) kvt_die "usage: $0 meta|meta-ec|meta-churn|meta-resend|data-ec|data-rep|data-split" ;;
esac
hpool=${spec%%/*}

. "$KVT_HOME/mig.sh"
. "$KVT_HOME/watch.sh"
size=2048
writer= split_set=
cleanup() {
    kvt_vm_kill_all
    if [ -n "$writer" ]; then
        kill "$writer" 2> /dev/null || true
        wait "$writer" 2> /dev/null || true
    fi
    ceph osd unset norecover > /dev/null 2>&1 || true
    [ -z "$split_set" ] || ceph config rm mon osd_pool_default_flag_ec_optimizations || true
    rbd_rm rbd/$pool
    kvt_pool_rm $pool   # the target, and with it its source
    kvt_pool_rm $dpool
    ceph osd erasure-code-profile rm kvt-$pool-t > /dev/null 2>&1 || true
    mig_undo
}

trap cleanup EXIT
cleanup
rm -f "$stop" "$ops"

kvt_rbd_pool
mig_prepare
if [ $kind = data-ec ]; then
    kvt_ec_pool $pool 2 1 4096 rbd 8
else
    ceph osd pool create $pool $pgs $pgs replicated --autoscale-mode=off > /dev/null
    ceph osd pool application enable $pool rbd > /dev/null
fi
case $kind in
    meta*) rbd pool init $pool ;;
    *) ceph osd erasure-code-profile set kvt-$pool-t k=$tk m=$tm \
           crush-failure-domain=osd stripe_unit=4096 > /dev/null ;;
esac
[ $kind != meta-ec ] || kvt_ec_pool $dpool 2 1 4096
case $kind in
    meta|meta-churn|meta-resend) rbd create --size 2048M --image-feature layering,exclusive-lock $spec ;;
    meta-ec) rbd create --size 2048M --image-feature layering,exclusive-lock --data-pool $dpool $spec ;;
    *) rbd create --size 2048M --image-feature layering,exclusive-lock --data-pool $pool $spec ;;
esac
info=$(rbd info $spec --format json)
header=rbd_header.$(echo "$info" | python3 -c 'import json, sys; print(json.load(sys.stdin)["id"])')
prefix=$(echo "$info" | python3 -c 'import json, sys; print(json.load(sys.stdin)["block_name_prefix"])')
echo "filling $pool with $fill objects of 4 KiB"
rados -p $pool bench 3600 write -b 4096 -O 4096 -t 32 --max-objects "$fill" \
    --no-cleanup --run-name kvt-fill > /dev/null
kvt_keep_op_history
# every PG of the pool migrates at once (unless it has more than the target)
ceph config set mon mon_pool_migration_max_pg_ratio 1
ceph osd set norecover > /dev/null
kvt_wait_clean
eval "$(mig state $pool)"
src=$mig_id
eval "$(mig state $hpool)"
hpool_id=$mig_id

kvt_vm_start $vm mig-watch.cmd SPEC=$spec OPTS="$opts" OBJS=32 CHURN=$churn \
    MAXT=$(( KVT_TIMEOUT - 300 ))
kvt_vm_wait_mark $vm 'MW-READY' 900 || { kvt_vm_kill $vm; kvt_vm_wait $vm || true; exit 1; }
gid=$(grep -ao 'MW-CLIENT [0-9]*' "$console" | head -1 | cut -d' ' -f2)
[ -n "$gid" ] || kvt_die "the guest did not say which client it is"
python3 "$KVT_HOME/kvt_mig.py" writer $hpool $pool 64 32 "$stop" $pause > "$KVT_OUT/$vm.writer" 2>&1 &
writer=$!
sleep 5
check before
read -r _ pg0 gen0 _ <<< "$(linger)"
echo "the kernel's watch on $header: PG $pg0, register_gen $gen0"

if [ -n "${KVT_MIG_HELD:-}" ]; then
    # to try the early end of a hold: an object of the image becomes the
    # first of its PG, the one whose writes an OSD keeps waiting in a hold
    pgid=$(ceph osd map $pool $prefix.0000000000000001 -f json |
           python3 -c 'import json, sys; print(json.load(sys.stdin)["pgid"])')
    rados -p $pool --pgid $pgid ls | sed "/^$prefix\./,\$d" | grep '^benchmark_data' |
        while read -r o; do rados -p $pool rm "$o"; done
    echo "KVT_MIG_HELD: the first object of PG $pgid is now $(rados -p $pool --pgid $pgid ls | head -1)"
fi

if [ $kind = data-split ]; then
    ceph config set mon osd_pool_default_flag_ec_optimizations true
    split_set=1
    sleep 2
fi
echo "migrating: ceph osd pool migrate $pool ${margs[*]}"
ceph osd pool migrate $pool "${margs[@]}"
[ -z "$split_set" ] || ceph config rm mon osd_pool_default_flag_ec_optimizations
eval "$(mig state $pool)"
[ "$mig_state" = migrating ] || kvt_die "the migration did not start: $mig_state"
tgt=$mig_id
echo "target pool $tgt, flags $mig_flags"
kvt_vm_wait_mark $vm "MW-MAP .*pool_migration $src src -?[0-9]+ target $tgt .*migrating_pgs \[[0-9a-f]" 300 ||
    kvt_fail "the guest's kernel did not see the migration start"
check "held, nothing moved" hold

if [ -n "$hold_ended" ]; then
    echo "no check half way: the first hold had to end"
else
    rc=0
    mig pulse $pool 0.5 || rc=$?
    case $rc in
        0) check "held, half moved" hold ;;
        3) echo "the migration was done within a pulse of recovery: no check half way" ;;
        *) kvt_fail "the migration did not get half way" ;;
    esac
fi
ceph osd unset norecover > /dev/null

t0=$(date +%s) n=0
while :; do
    eval "$(mig state $pool)"
    [ "$mig_state" = migrating ] || break
    [ $(( $(date +%s) - t0 )) -lt "${KVT_MIG_TIMEOUT:-3600}" ] ||
        { kvt_fail "the migration did not finish"; break; }
    if [ $n -lt 5 ] && [ $(( $(date +%s) - t0 )) -ge $(( 8 * (n + 1) )) ]; then
        n=$((n + 1))
        check "moving $n"
    fi
    sleep 1
done
echo "the rest of the migration took $(( $(date +%s) - t0 ))s ($n checks during it)"
sleep 5
check after
sleep 10
check "after 2"

touch "$stop"
if wait $writer; then
    echo "librbd writer: $(tail -1 "$KVT_OUT/$vm.writer")"
else
    kvt_fail "librbd writer: $(tail -3 "$KVT_OUT/$vm.writer" | tr '\n' ' ')"
fi
writer=
kvt_vm_send $vm stop || true
kvt_vm_wait $vm || kvt_fail "the guest's data checks"
grep -aE 'MW-CYCLE [0-9]+ FAIL|MW (check|write|churn) |MW-CHURN' "$console" | head -10
# header requests the kernel sent again or that waited, seen every half second
grep -a 'MW-REQ' "$console" | tail -6

read -r osd pg gen state <<< "$(linger)"
echo "the kernel's watch on $header at the end: $osd, PG $pg, register_gen $gen, $state"
case $kind in
    meta*) want=$tgt ;;
    *) want=$hpool_id ;;
esac
[ "${pg%%.*}" = "$want" ] ||
    kvt_fail "the kernel's watch on $header is on pool ${pg%%.*}, not $want"
primary=$(ceph osd map $hpool $header -f json |
          python3 -c 'import json, sys; print(json.load(sys.stdin)["acting_primary"])')
[ "$osd" = "osd$primary" ] ||
    kvt_fail "the kernel's watch on $header is on $osd, not on its PG's primary osd.$primary"
case $kind in
    meta*) [ "${gen:-0}" -gt "${gen0:-0}" ] ||
               kvt_fail "the kernel did not register its watch again ($gen0 -> $gen)" ;;
esac
echo "the watch was registered again $(( ${gen:-0} - ${gen0:-0} )) times"

if [ $kind = data-split ]; then
    mig snap "$ops" "$gid" "$prefix"
    eval "$(mig ops "$ops" $src)"
    [ $(( ops_target_direct + ops_target_split )) -gt 0 ] ||
        kvt_fail "no EC direct or split read on the target after the migration"
fi

kvt_end
