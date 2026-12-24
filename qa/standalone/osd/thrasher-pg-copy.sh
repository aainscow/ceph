#!/usr/bin/env bash
#
# DNM reproducer for the OSD thrasher's ceph-objectstore-tool PG move
# (qa/tasks/ceph_manager.py OSDThrasher.kill_osd). Pool size 2, min_size 1, one
# PG on [X,Y]: X goes down, Y acknowledges writes alone, then Y and a third OSD Z
# go down. The thrasher exports the PG from Y and imports it into Z.
#
# TEST_move_removes_exporter_copy: as the thrasher did, the PG is also removed
# from Y. Y and X come back before Z; peering takes Y's empty info for the
# interval Y served alone and goes active on X's older log. Expect a failure
# here: the writes are lost.
# TEST_copy_keeps_exporter_copy: the fix, Y keeps its copy. The writes survive.
#
source $CEPH_ROOT/qa/standalone/ceph-helpers.sh

function run() {
    local dir=$1
    shift

    export CEPH_MON="127.0.0.1:7386" # git grep '\<7386\>' : there must be only one
    export CEPH_ARGS
    CEPH_ARGS+="--fsid=$(uuidgen) --auth_cluster_required=none --auth_service_required=none --auth_client_required=none "
    CEPH_ARGS+="--mon-host=$CEPH_MON "
    CEPH_ARGS+="--osd_pool_default_pg_autoscale_mode=off "

    local funcs=${@:-$(set | sed -n -e 's/^\(TEST_[0-9a-z_]*\) .*/\1/p')}
    for func in $funcs ; do
        setup $dir || return 1
        $func $dir || return 1
        teardown $dir || return 1
    done
}

function pg_state() {
    ceph pg ls -f json 2>/dev/null | jq -r --arg p $1 '.pg_stats[] | select(.pgid == $p) | .state'
}

# active, not stale, with the given number of OSDs acting
function wait_active() {
    local pgid=$1
    local nacting=$2
    for i in $(seq 1 180); do
        local state=$(pg_state $pgid)
        local acting=$(ceph pg map $pgid -f json 2>/dev/null | jq '.acting | length')
        if [[ $state == *active* && $state != *stale* && $acting == $nacting ]]; then
            echo "pg $pgid $state acting $(ceph pg map $pgid -f json | jq -c .acting)"
            return 0
        fi
        sleep 1
    done
    ceph pg ls
    return 1
}

function stop_osd() {
    local dir=$1
    local id=$2
    kill_daemons $dir KILL osd.$id || return 1
    ceph osd down osd.$id
}

function count_missing() {
    local n=$1
    local missing=0
    for i in $(seq 1 $n); do
        timeout 60 rados -p test stat obj$i > /dev/null 2>&1 || missing=$((missing + 1))
    done
    echo $missing
}

function pg_move() {
    local dir=$1
    local remove=$2
    local n=20

    run_mon $dir a --osd_pool_default_size=2 || return 1
    run_mgr $dir x || return 1
    for id in 0 1 2; do
        run_osd $dir $id || return 1
    done
    ceph osd pool create test 1 1 || return 1
    ceph osd pool set test size 2 || return 1
    ceph osd pool set test min_size 1 || return 1
    ceph osd pool application enable test rados || return 1
    ceph osd set noout
    wait_for_clean || return 1

    local pgid=$(ceph pg ls-by-pool test -f json | jq -r '.pg_stats[0].pgid')
    local x=$(ceph pg map $pgid -f json | jq -r '.acting[0]')
    local y=$(ceph pg map $pgid -f json | jq -r '.acting[1]')
    local z=$(echo 0 1 2 | tr ' ' '\n' | grep -v -x -e $x -e $y)
    echo "pg $pgid on [$x,$y]; osd.$z is the importer"
    rados -p test put obj0 /etc/group || return 1

    stop_osd $dir $x || return 1
    wait_active $pgid 1 || return 1
    for i in $(seq 1 $n); do
        rados -p test put obj$i /etc/group || return 1
    done
    echo "osd.$y acknowledged $n writes alone"

    stop_osd $dir $y || return 1
    stop_osd $dir $z || return 1
    ceph-objectstore-tool --data-path $dir/$y --op export --pgid $pgid --file $dir/exp || return 1
    if [ $remove = 1 ]; then
        ceph-objectstore-tool --data-path $dir/$y --op remove --pgid $pgid --force || return 1
    fi
    ceph-objectstore-tool --data-path $dir/$z --op import --file $dir/exp || return 1

    # the exporter and the old primary return before the importer
    activate_osd $dir $y || return 1
    activate_osd $dir $x || return 1
    wait_active $pgid 2 || return 1
    local missing=$(count_missing $n)
    echo "with osd.$x and osd.$y back: $missing of $n writes missing"

    activate_osd $dir $z || return 1
    wait_for_osd up $z || return 1
    sleep 10
    local missing_z=$(count_missing $n)
    echo "with osd.$z back too: $missing_z of $n writes missing"

    [ $missing = 0 ] && [ $missing_z = 0 ] || return 1
}

function TEST_move_removes_exporter_copy() {
    pg_move $1 1
}

function TEST_copy_keeps_exporter_copy() {
    pg_move $1 0
}

main thrasher-pg-copy "$@"

# Local Variables:
# compile-command: "cd ../.. ; make -j4 && test/osd/thrasher-pg-copy.sh"
# End:
