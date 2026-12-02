#!/usr/bin/env bash
# pg_upmap_primary and primary_temp entries move a replicated PG's primary,
# and the kernel must send that PG's ops to the new primary.
#
# A replicated pool of size 3 holds an image; the test uses up to two
# objects in each of five of its PGs.  Before a guest maps it, two of the
# PGs get a pg-upmap-primary to the second OSD of their acting set and one a
# primary-temp to the third, so that the guest's first map is a full map
# with the entries.  The guest writes,
# reads back and compares.  Then, while it stays mapped, those entries are
# removed and two other PGs get a pg-upmap-primary (incrementals that add
# and remove entries); the guest reads the old data, writes new data and
# reads it back.  The guest maps without read_from_replica, so each op is
# for the primary.
#
# Judged by data and by the OSDs' op histories (kvt_ops.py): in each phase
# every op of the guest on those objects went to the acting primary that
# `ceph osd map` gives, and the PGs whose primary an entry moved (or an
# entry's removal moved back) got writes there.  Before judging the kernel
# the test checks that the cluster moved the primaries as the entries say.
#
# No reads from replicas here: with a primary_temp the acting primary is
# not the first OSD of the acting set, and calc_target() warns when it picks
# a replica for such a PG.
set -e
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_kernel_has pg_upmap_primaries || kvt_die "kernel $KVT_SHA has no pg_upmap_primaries"
kvt_keep_op_history
[ "$KVT_TIMEOUT" -ge 3600 ] || KVT_TIMEOUT=3600

pool=kvt-upp
work=$KVT_OUT/t_upmap_primary
state=$KVT_OUT/t_upmap_primary.state
vm=upp

wait_for() {    # wait_for <seconds> <command>...
    local end=$(( $(date +%s) + $1 ))
    shift
    until "$@"; do
        [ "$(date +%s)" -lt "$end" ] || return 1
        sleep 2
    done
}
epoch() {
    ceph osd dump -f json | python3 -c 'import json, sys; print(json.load(sys.stdin)["epoch"])'
}

note() { echo "$*" >> "$state"; }
undo() {
    local lines line what arg
    [ -f "$state" ] || return 0
    mapfile -t lines < <(tac "$state")
    for line in "${lines[@]}"; do
        read -r what arg <<< "$line"
        case $what in
            balancer) ceph balancer on ;;
            compat) ceph osd set-require-min-compat-client "$arg" ;;
        esac > /dev/null 2>&1
    done
    rm -f "$state"
}
cleanup() {
    set +e
    kvt_vm_kill_all
    rbd rm --no-progress rbd/$pool > /dev/null 2>&1
    ceph osd rm-pg-upmap-primary-all $pool > /dev/null 2>&1
    kvt_pool_rm $pool
    undo
}
trap cleanup EXIT
cleanup
set -e
rm -rf "$work"
mkdir -p "$work"

pm_seq=0
pm_do() {       # pm_do <command> [arg]: run it in the guest, return its rc
    local rc
    pm_seq=$((pm_seq + 1))
    kvt_vm_send $vm "$pm_seq $*" || return 1
    kvt_vm_wait_mark $vm "KVT-MARK DONE $pm_seq rc=" 1800 || return 1
    rc=$(sed -n "s/.*KVT-MARK DONE $pm_seq rc=\([0-9]*\).*/\1/p" "$KVT_OUT/$vm/console" | tail -1)
    return "${rc:-1}"
}

# objmap <file>: the objects' PGs and primaries now, tagged as in $work/tags
objmap() {
    # shellcheck disable=SC2086
    python3 "$KVT_HOME/kvt_ops.py" map $pool $names |
        awk 'NR == FNR {t[$1] = $2; next} {print $1, $2, $3, $4, ($2 in t) ? t[$2] : "-"}' \
            "$work/tags" - > "$1"
}
# primaries <map> <tag> <want>: every object of the tag has the primary that
# <want> names: "a<i>" the i-th OSD of its CRUSH acting set, before any entry
primaries() {
    awk -v tag="$2" -v want="$3" 'NR == FNR {split($4, a, ","); c[$1] = a[substr(want, 2) + 1]; next}
        $5 == tag && $3 != c[$1] {print "object " $1 " of " tag ": primary osd." $3 ", wanted osd." c[$1]; bad = 1}
        END {exit bad}' "$work/crush" "$1"
}

if [ "$(ceph balancer status -f json | python3 -c 'import json, sys; print(json.load(sys.stdin)["active"])')" = True ]; then
    note balancer
    ceph balancer off
fi
old=$(ceph osd get-require-min-compat-client)
case $old in
    reef|squid|tentacle|umbrella|vampire) ;;
    *)
        note compat "$old"
        ceph osd set-require-min-compat-client reef > /dev/null 2>&1 ||
            ceph osd set-require-min-compat-client reef --yes-i-really-mean-it > /dev/null ;;
esac

kvt_rbd_pool
kvt_rep_pool $pool 3
ceph osd pool set $pool pg_autoscale_mode off > /dev/null
prefix=$(kvt_image rbd $pool 128M $pool)
kvt_wait_clean 600

# five PGs and up to two objects in each, from the image's first 32
# objects: g1 and g3 get entries before the guest maps, g2 while it is
# mapped
# shellcheck disable=SC2046
python3 "$KVT_HOME/kvt_ops.py" map $pool \
    $(for i in $(seq 0 31); do printf '%s.%016x ' "$prefix" "$i"; done) > "$work/all"
read -r -a pgs <<< "$(awk '!seen[$2]++ {printf "%s ", $2}' "$work/all")"
[ ${#pgs[@]} -ge 5 ] || kvt_die "32 objects are in ${#pgs[@]} PGs; 5 are needed"
pgs=("${pgs[@]:0:5}")
awk -v pgs=" ${pgs[*]} " 'index(pgs, " " $2 " ") && n[$2]++ < 2' "$work/all" > "$work/crush"
names=$(awk '{printf "%s ", $1}' "$work/crush")
objs=
for n in $names; do
    objs="$objs $((16#${n##*.}))"
done
echo "objects$objs in PGs ${pgs[*]}"
{
    echo "${pgs[0]} g1"; echo "${pgs[1]} g1"
    echo "${pgs[2]} g2"; echo "${pgs[3]} g2"
    echo "${pgs[4]} g3"
} > "$work/tags"
acting_of() { awk -v pg="$1" -v i="$2" '$2 == pg {split($4, a, ","); print a[i + 1]; exit}' "$work/crush"; }

for pg in "${pgs[0]}" "${pgs[1]}"; do
    ceph osd pg-upmap-primary "$pg" "$(acting_of "$pg" 1)" > /dev/null
done
ceph osd primary-temp "${pgs[4]}" "$(acting_of "${pgs[4]}" 2)" > /dev/null
kvt_wait_clean 600
e1=$(epoch)
objmap "$work/map1"
primaries "$work/map1" g1 a1 && primaries "$work/map1" g3 a2 && primaries "$work/map1" g2 a0 ||
    kvt_fail "the cluster did not move the primaries as the entries say"

kvt_vm_start $vm pgmap-io.cmd SPEC=rbd/$pool OPTS= OBJS="$objs"
kvt_vm_wait_mark $vm 'KVT-MARK READY' 600 || { kvt_vm_kill $vm; exit 1; }
client=$(sed -n 's/.*KVT-MARK CLIENT \([0-9]*\).*/\1/p' "$KVT_OUT/$vm/console" | head -1)
{ pm_do write 1 && pm_do check 1; } || kvt_fail "data with the first entries"
pm_do show || true
e1end=$(epoch)

for pg in "${pgs[0]}" "${pgs[1]}"; do
    ceph osd rm-pg-upmap-primary "$pg" > /dev/null
done
ceph osd rm-primary-temp "${pgs[4]}" > /dev/null
for pg in "${pgs[2]}" "${pgs[3]}"; do
    ceph osd pg-upmap-primary "$pg" "$(acting_of "$pg" 1)" > /dev/null
done
sleep 5
kvt_wait_clean 600
e2=$(epoch)
objmap "$work/map2"
primaries "$work/map2" g1 a0 && primaries "$work/map2" g3 a0 && primaries "$work/map2" g2 a1 ||
    kvt_fail "the cluster did not move the primaries as the changed entries say"
pm_do epoch "$e2" || kvt_fail "the guest did not get osdmap $e2"
pm_do check 1 || kvt_fail "data written before the entries changed"
{ pm_do write 2 && pm_do check 2; } || kvt_fail "data with the changed entries"
pm_do show || true
pm_seq=$((pm_seq + 1))
kvt_vm_send $vm "$pm_seq end" || true
kvt_vm_wait $vm || kvt_fail "the guest's data checks"

python3 "$KVT_HOME/kvt_ops.py" dump "$prefix" > "$work/ops"
python3 "$KVT_HOME/kvt_ops.py" check --client "$client" --min-epoch "$e1" \
    --max-epoch "$e1end" --no-direct --need write:g1=2 --need write:g3=1 \
    --need read:g1=2 "$work/ops" "$work/map1" ||
    kvt_fail "ops with the entries from the full map"
python3 "$KVT_HOME/kvt_ops.py" check --client "$client" --min-epoch "$e2" \
    --no-direct --need write:g1=2 --need write:g2=2 --need write:g3=1 \
    "$work/ops" "$work/map2" ||
    kvt_fail "ops with the entries changed by incrementals"

kvt_end
