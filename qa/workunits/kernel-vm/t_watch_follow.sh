#!/usr/bin/env bash
# A kernel RBD client's watch on its image header stays with the header.
#
# The guest (guest/mig-watch.cmd) maps an image of a replicated pool and
# checks and rewrites its blocks in a loop.  The host changes where the
# header is served, one change at a time:
#   primary_temp   another OSD of the header's PG is made its primary, and
#                  the mapping is removed again
#   pg_temp        the PG's acting set gets another order (the OSDs drop
#                  the mapping themselves once they have peered)
#   primary down   the primary is marked down and kept down, then let up
#   primary out    the primary is marked out, then in
#   split          the pool's PGs split in two; the image is made so that
#                  its header is in a new PG afterwards
#   merge          and they merge again
# After each, the kernel's watch must be registered again (debugfs osdc, as
# the guest reports it: register_gen up, committed) in the PG the header is
# in and on that PG's acting primary, a notify to the header must be acked
# by the kernel, a resize must reach it and rbd status must list it.
#
# Then the pool gets a quota that makes it full, and a second guest
# (guest/watch-full.cmd) maps another image of it: the map must wait with
# the request that registers its watch paused, and complete once the quota
# is gone.
set -e
: "${KVT_TIMEOUT:=3600}"
. "$(dirname "$0")/lib.sh"
. "$KVT_HOME/watch.sh"
kvt_setup

pool=kvt-watch
spec=$pool/img
fspec=$pool/img-full
hpool=$pool
vm=wfollow
console=$KVT_OUT/$vm/console
size=1024
opts=osd_request_timeout=${KVT_WATCH_REQ_TIMEOUT:-300}

down=
cleanup() {
    kvt_vm_kill_all
    [ -z "$down" ] || kvt_osd_up "$down" || true
    ceph osd pool set-quota $pool max_objects 0 > /dev/null 2>&1 || true
    rbd_rm $spec
    rbd_rm $fspec
    kvt_pool_rm $pool
}
trap cleanup EXIT
cleanup

jget() { python3 -c 'import json, sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1"; }
header_of() {   # <spec>
    echo "rbd_header.$(rbd info "$1" --format json | jget id)"
}
# where <object> of the pool is now: "<pgid> <acting primary> <acting,...>"
where() {
    ceph osd map $pool "$1" -f json | python3 -c '
import json, sys
m = json.load(sys.stdin)
print(m["pgid"], m["acting_primary"], ",".join(str(o) for o in m["acting"]))'
}
# follows <what> <register_gen before>: the watch is registered again, in
# the header's PG and on its primary
follows() {
    local t pgid primary osd pg gen state
    for t in $(seq 90); do
        read -r pgid primary _ <<< "$(where $header)"
        read -r osd pg gen state <<< "$(linger)"
        [ "$osd" = "osd$primary" ] && [ "$pg" = "$pgid" ] && [ "${gen:-0}" -gt "$2" ] &&
            case $state in WC/0) true ;; *) false ;; esac && break
        sleep 1
    done
    echo "$1: header in PG $pgid on osd.$primary; the kernel's watch: $osd, PG $pg, register_gen $2 -> $gen, $state"
    [ "$osd" = "osd$primary" ] && [ "$pg" = "$pgid" ] ||
        kvt_fail "$1: the kernel's watch is on $osd in PG $pg, the header in PG $pgid on osd.$primary"
    [ "${gen:-0}" -gt "$2" ] || kvt_fail "$1: the kernel did not register its watch again"
    case $state in
        WC/0) ;;
        *) kvt_fail "$1: the kernel's watch is not registered: $state" ;;
    esac
    check "$1"
}
gen() {
    local g
    g=$(linger | cut -d' ' -f3)
    echo "${g:-0}"
}
# pgs_to <n> <seconds>: set the pool's pg_num and wait for pg_num and pgp_num
pgs_to() {
    local end=$(( $(date +%s) + $2 ))
    ceph osd pool set $pool pg_num "$1" > /dev/null
    until [ "$(ceph osd pool get $pool pg_num -f json | jget pg_num)" = "$1" ] &&
          [ "$(ceph osd pool get $pool pgp_num -f json | jget pgp_num)" = "$1" ]; do
        [ "$(date +%s)" -lt "$end" ] || { kvt_fail "the pool did not get to $1 PGs in $2 s"; return 0; }
        sleep 2
    done
    kvt_wait_clean 600
}

ceph osd pool create $pool 8 8 replicated > /dev/null
ceph osd pool set $pool pg_autoscale_mode off > /dev/null
rbd pool init $pool
# an image whose header is in a new PG once the 8 PGs are 16
for try in 1 2 3 4 5 6 7 8 9 10 11 12; do
    rbd create --size ${size}M --image-feature layering,exclusive-lock $spec
    header=$(header_of $spec)
    seed=$(ceph osd map $pool $header -f json | jget raw_pgid)
    [ $(( 0x${seed#*.} & 8 )) != 0 ] && break
    rbd rm --no-progress $spec > /dev/null
    header=
done
[ -n "$header" ] || kvt_die "no image whose header moves in a split"
rbd create --size 64M --image-feature layering $fspec
fheader=$(header_of $fspec)
kvt_wait_clean

kvt_vm_start $vm mig-watch.cmd SPEC=$spec OPTS="$opts" OBJS=16 MAXT=$(( KVT_TIMEOUT - 300 ))
kvt_vm_wait_mark $vm 'MW-READY' 900 || { kvt_vm_kill $vm; kvt_vm_wait $vm || true; exit 1; }
gid=$(grep -ao 'MW-CLIENT [0-9]*' "$console" | head -1 | cut -d' ' -f2)
[ -n "$gid" ] || kvt_die "the guest did not say which client it is"
check before
read -r pgid primary acting <<< "$(where $header)"
echo "$header: PG $pgid, acting [$acting], primary osd.$primary; the kernel's watch: $(linger)"

other=$(echo "$acting" | tr , '\n' | grep -vx "$primary" | head -1)
g=$(gen)
ceph osd primary-temp $pgid $other > /dev/null
follows "primary_temp osd.$other" "$g"
g=$(gen)
ceph osd rm-primary-temp $pgid > /dev/null 2>&1 || ceph osd primary-temp $pgid -1 > /dev/null
follows "primary_temp removed" "$g"

kvt_wait_clean
read -r pgid primary acting <<< "$(where $header)"
g=$(gen)
ceph osd pg-temp $pgid $(echo "$acting" | tr , '\n' | tac | tr '\n' ' ') > /dev/null
sleep 5
kvt_wait_clean
follows "pg_temp" "$g"

read -r pgid primary acting <<< "$(where $header)"
g=$(gen)
down=$primary
kvt_osd_down $primary
follows "primary osd.$primary down" "$g"
g=$(gen)
kvt_osd_up $primary
down=
kvt_wait_clean
follows "osd.$primary up again" "$g"

read -r pgid primary acting <<< "$(where $header)"
g=$(gen)
ceph osd out $primary > /dev/null
follows "primary osd.$primary out" "$g"
g=$(gen)
ceph osd in $primary > /dev/null
kvt_wait_clean 600
follows "osd.$primary in again" "$g"

read -r pgid primary acting <<< "$(where $header)"
g=$(gen)
pgs_to 16 600
read -r pgid2 _ <<< "$(where $header)"
[ "$pgid2" != "$pgid" ] || kvt_fail "split: the header stayed in PG $pgid"
follows "split" "$g"
g=$(gen)
pgs_to 8 1200
follows "merge" "$g"

kvt_vm_send $vm stop || true
kvt_vm_wait $vm || kvt_fail "the guest's data checks"
grep -aE 'MW-CYCLE [0-9]+ FAIL|MW (check|write) ' "$console" | head -10

# a full pool
vm=wfull
console=$KVT_OUT/$vm/console
ceph osd pool set-quota $pool max_objects 1 > /dev/null
end=$(( $(date +%s) + 180 ))
until ceph osd pool ls detail | grep "^pool [0-9]* '$pool' " | grep -q full_quota; do
    [ "$(date +%s)" -lt "$end" ] || kvt_die "the pool did not become full by its quota"
    sleep 2
done
kvt_vm_start $vm watch-full.cmd SPEC=$fspec OPTS="$opts"
kvt_vm_wait_mark $vm 'WF-TRY' 900 || { kvt_vm_kill $vm; kvt_vm_wait $vm || true; exit 1; }
sleep 20
if grep -aq 'WF-MAPPED' "$console"; then
    kvt_fail "full pool: the map did not wait for its watch"
else
    grep -aE 'WF-(REQ|LINGER)' "$console" | tail -2
    grep -a 'WF-REQ' "$console" | tail -1 | grep -q " $fheader paused watch-watch" ||
        kvt_fail "full pool: no paused request registers the watch on $fheader"
fi
ceph osd pool set-quota $pool max_objects 0 > /dev/null
kvt_vm_wait_mark $vm 'WF-MAPPED rc=0' 300 ||
    kvt_fail "full pool: the map did not complete when the pool had room again"
kvt_vm_wait $vm || kvt_fail "the second guest"
grep -a 'WF-LINGER' "$console" | tail -1
grep -a 'WF-LINGER' "$console" | tail -1 | grep -q " $fheader [0-9]* WC/0" ||
    kvt_fail "full pool: the watch on $fheader was not registered"

kvt_end
