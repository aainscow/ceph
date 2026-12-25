#!/usr/bin/env bash
# On an optimized EC pool an OSD that is down gives a primary-first pg_temp,
# and the kernel must put it back in shard order to find each shard's OSD.
#
# Each pool (default: optimized EC 2+1, 4+2, and 2+1 over two zones) holds
# an image that a guest maps with read_from_replica=balance and writes 64
# KiB at the start of 8 objects.  The OSD of shard 0 of the first object's
# PG is then marked down and kept in: shard 1, which cannot be primary,
# would lead the up set, so the OSDs ask for a pg_temp that the monitors
# store with the shards that can be primary first, and the first parity
# shard becomes the primary.  The guest, which got there by incremental
# maps, reads the data back whole, in single chunks (direct reads to the
# shards) and across chunks, writes it anew and reads again; a second guest
# does the same from a full map that holds the pg_temp.  With the first
# pool the OSD then comes back and the OSD of shard 1 of that PG is marked
# out: CRUSH replaces it at its shard and the second guest's I/O follows.
# Between a guest's writes and its reads the host writes filler to every
# PG (kvt_settle), so that the shards serve the direct reads.
#
# Judged by data (every read compared with what was written) and by the
# OSDs' op histories (kvt_ops.py): with every OSD up, and again in the
# pg_temp map, every op of each guest went to the OSD of the shard its pgid
# names, as `ceph osd map` gives the acting set (the monitors undo the
# primary-first order); writes and reads that are not direct went to the
# acting primary; a single-chunk direct read went to its chunk's data
# shard; and on the PGs with the pg_temp there were writes, and direct
# reads that shards which cannot be primary served.  A kernel that took the
# stored order for the acting set sends those to the wrong OSD or names the
# wrong shard.  Before judging the kernel the test checks what it relies on
# in the cluster: shard 0 a hole, the first parity shard the primary, the
# pg_temp in primary-first order.
#
# KVT_PF_PROFILES: the pools, as k+m or "zone" (default "2+1 4+2 zone";
# zone needs two CRUSH hosts and three monitors, and turns on stretch mode
# in the monitors while its pool exists).  KVT_PF_OUT=0 skips the out step,
# which is also skipped on a cluster with no OSD beyond the first pool's.
set -e
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_need_direct_reads
kvt_keep_op_history
[ "$KVT_TIMEOUT" -ge 7200 ] || KVT_TIMEOUT=7200

profiles=${KVT_PF_PROFILES:-2+1 4+2 zone}
objs="0 1 2 3 4 5 6 7"
work=$KVT_OUT/t_primary_first
state=$KVT_OUT/t_primary_first.state

osdq() {
    ceph osd dump -f json | python3 -c '
import json, sys
d = json.load(sys.stdin)
a = sys.argv[2:]
print(eval(sys.argv[1]))' "$@"
}
epoch() { osdq 'd["epoch"]'; }
wait_for() {    # wait_for <seconds> <command>...
    local end=$(( $(date +%s) + $1 ))
    shift
    until "$@"; do
        [ "$(date +%s)" -lt "$end" ] || return 1
        sleep 2
    done
}
has_pg_temp() { [ "$(osdq 'any(e["pgid"] == a[0] for e in d["pg_temp"])' "$1")" = True ]; }
all_active() {
    ceph pg stat -f json | python3 -c '
import json, sys
s = json.load(sys.stdin)["pg_summary"]
n = sum(x["num"] for x in s["num_pg_by_state"] if "active" in x["name"].split("+"))
sys.exit(0 if n == s["num_pgs"] else 1)'
}
none_on() {     # none_on <osd> <map file>: no object of the map has the OSD
    ! awk -v o="$1" '{n = split($4, a, ","); for (i = 1; i <= n; i++) if (a[i] == o) f = 1} END {exit !f}' "$2"
}
moved_off() {   # moved_off <osd> <map file> <pool> <object>...: none on the OSD
    local osd=$1 f=$2
    shift 2
    python3 "$KVT_HOME/kvt_ops.py" map "$@" > "$f" && none_on "$osd" "$f"
}
split_reads() { ceph osd pool ls detail | grep "'$1'" | grep -q split_reads; }
pf_pool() { [ "$1" = zone ] && echo kvt-pf-zone || echo "kvt-pf-${1/+/}"; }
crush_hosts() {
    ceph osd tree -f json | python3 -c '
import json, sys
print(" ".join(n["name"] for n in json.load(sys.stdin)["nodes"] if n["type"] == "host"))'
}

note() { echo "$*" >> "$state"; }
undo() {
    local lines line what arg
    [ -f "$state" ] || return 0
    mapfile -t lines < <(tac "$state")
    for line in "${lines[@]}"; do
        read -r what arg <<< "$line"
        case $what in
            down) ceph osd unset-group noup,noout "osd.$arg" ;;
            in) ceph osd in "$arg" ;;
            balancer) ceph balancer on ;;
        esac > /dev/null 2>&1
    done
    rm -f "$state"
}
cleanup() {
    local p
    set +e
    kvt_vm_kill_all
    for p in $profiles; do
        rbd rm --no-progress "rbd/$(pf_pool "$p")" > /dev/null 2>&1
        kvt_pool_rm "$(pf_pool "$p")"
    done
    undo
}
trap cleanup EXIT
cleanup
set -e
rm -rf "$work"
mkdir -p "$work"

zones_setup() {
    local hosts mons i
    read -r -a hosts <<< "$(crush_hosts)"
    read -r -a mons <<< "$(ceph mon dump -f json 2>/dev/null | python3 -c '
import json, sys
print(" ".join(m["name"] for m in json.load(sys.stdin)["mons"]))')"
    if [ ${#hosts[@]} != 2 ] || [ ${#mons[@]} -lt 3 ]; then
        echo "no pool over zones: ${#hosts[@]} CRUSH hosts and ${#mons[@]} monitors"
        return 1
    fi
    for ((i = 0; i < ${#mons[@]} - 1; i++)); do
        ceph mon set_location "${mons[i]}" "host=${hosts[i % 2]}" > /dev/null
    done
    ceph mon set_location "${mons[-1]}" host=kvt-tiebreaker > /dev/null
}

# guest commands (guest/pgmap-io.cmd)
pm_seq=0
pm_start() {    # pm_start <vm> <image>: boot and map; sets pm_client
    kvt_vm_start "$1" pgmap-io.cmd SPEC="rbd/$2" OPTS=read_from_replica=balance OBJS="$objs"
    if ! kvt_vm_wait_mark "$1" 'KVT-MARK READY' 600; then
        kvt_vm_kill "$1"
        return 1
    fi
    pm_client=$(sed -n 's/.*KVT-MARK CLIENT \([0-9]*\).*/\1/p' "$KVT_OUT/$1/console" | head -1)
}
pm_do() {       # pm_do <vm> <command> [arg]: run it in the guest, return its rc
    local vm=$1 rc
    shift
    pm_seq=$((pm_seq + 1))
    kvt_vm_send "$vm" "$pm_seq $*" || return 1
    kvt_vm_wait_mark "$vm" "KVT-MARK DONE $pm_seq rc=" 1800 || return 1
    rc=$(sed -n "s/.*KVT-MARK DONE $pm_seq rc=\([0-9]*\).*/\1/p" "$KVT_OUT/$vm/console" | tail -1)
    return "${rc:-1}"
}
pm_end() {
    pm_seq=$((pm_seq + 1))
    kvt_vm_send "$1" "$pm_seq end" || true
    kvt_vm_wait "$1"
}

# tag_pre <osd>: tag each object of a map on stdin: pf if the OSD holds its
# shard 0, x if it holds another shard
tag_pre() {
    awk -v x="$1" '{n = split($4, a, ","); t = "-"
        for (i = 1; i <= n; i++) if (a[i] == x) t = (i == 1 ? "pf" : "x")
        print $1, $2, $3, $4, t}'
}
tag_has() {     # tag_has <osd> <tag>
    awk -v x="$1" -v tag="$2" '{n = split($4, a, ","); t = "-"
        for (i = 1; i <= n; i++) if (a[i] == x) t = tag
        print $1, $2, $3, $4, t}'
}
tag_like() {    # tag_like <tagged map>: the same tags on the map on stdin
    awk 'NR == FNR {t[$1] = $5; next} {print $1, $2, $3, $4, t[$1]}' "$1" -
}

# check_pf <map> <k> <zone size> <non-primary shards>: the PG of each
# object tagged pf is as the test needs it: shard 0 a hole, shard k the
# primary, and a pg_temp that is the acting set in primary-first order
check_pf() {
    ceph osd dump -f json > "$work/dump.json"
    python3 - "$@" "$work/dump.json" <<'EOF'
import json, sys
mapf, k, zs, np, dumpf = sys.argv[1:]
k, zs = int(k), int(zs)
np = {int(x) for x in np.split(',') if x}
NONE = 0x7fffffff
temps = {e['pgid']: e['osds'] for e in json.load(open(dumpf))['pg_temp']}
bad = seen = 0
for line in open(mapf):
    obj, pg, primary, acting, tag = line.split()[:5]
    if tag != 'pf':
        continue
    seen += 1
    acting = [int(x) for x in acting.split(',')]
    temp = temps.get(pg)
    why = []
    if acting[0] != NONE:
        why.append('shard 0 is on osd.%d, not a hole' % acting[0])
    if len(acting) <= k or int(primary) != acting[k]:
        why.append('the primary is osd.%s, not the OSD of shard %d' % (primary, k))
    order = [i for i in range(len(acting)) if i % zs not in np] + \
            [i for i in range(len(acting)) if i % zs in np]
    if not temp:
        why.append('no pg_temp')
    elif len(temp) != len(acting) or any(
            acting[s] not in (NONE, temp[pos]) for pos, s in enumerate(order)):
        why.append('the pg_temp is not the acting set in primary-first order')
    print('PF %s %s: acting %s, primary %s, pg_temp %s%s' % (
        obj, pg, acting, primary, temp, ''.join('; ' + w for w in why)))
    bad += bool(why)
sys.exit(1 if bad or not seen else 0)
EOF
}
pf_ready() {    # in pf_profile: map the objects again and check their PGs
    # shellcheck disable=SC2086
    python3 "$KVT_HOME/kvt_ops.py" map "$pool" $names | tag_like "$work/$pool.pre" > "$work/$pool.temp" &&
        check_pf "$work/$pool.temp" "$k" "$zs" "$np" > "$work/$pool.pf"
}

opscheck() {    # opscheck <pool> <what> <kvt_ops.py check options>
    local pool=$1 what=$2
    shift 2
    python3 "$KVT_HOME/kvt_ops.py" check "$@" || kvt_fail "$pool: $what"
}

pf_profile() {
    local spec=$1 k m zs pool pre names np x y pg0 vm1 vm2 c1 c2 e0 e1 e2 e3
    pool=$(pf_pool "$spec")
    if [ "$spec" = zone ]; then
        zones_setup || { echo "SKIP $pool"; return 0; }
        k=2 m=1 zs=3
        ceph osd erasure-code-profile set "kvt-$pool" k=2 m=1 stripe_unit=4096 \
            crush-failure-domain=osd > /dev/null
        if ! ceph osd pool create "$pool" --pg_num 8 --pgp_num 8 --pool_type erasure \
                --erasure_code_profile "kvt-$pool" --num_zones 2 \
                --zone_failure_domain host --osd_failure_domain osd > /dev/null; then
            kvt_fail "$pool: the pool over zones could not be made"
            return 0
        fi
        ceph osd pool set "$pool" allow_ec_overwrites true > /dev/null
        ceph osd pool application enable "$pool" rbd > /dev/null
        wait_for 120 split_reads "$pool" ||
            { kvt_fail "$pool: no split_reads flag"; return 0; }
    else
        k=${spec%+*} m=${spec#*+} zs=$((k + m))
        kvt_ec_pool "$pool" "$k" "$m"
    fi
    np=$(seq -s, 1 $((k - 1)))
    ceph osd pool set "$pool" pg_autoscale_mode off > /dev/null
    pre=$(kvt_image rbd "$pool" 64M "$pool")
    kvt_wait_clean 600
    names=$(for i in $objs; do printf '%s.%016x ' "$pre" "$i"; done)
    # shellcheck disable=SC2086
    python3 "$KVT_HOME/kvt_ops.py" map "$pool" $names > "$work/$pool.crush"
    read -r _ pg0 _ x <<< "$(head -1 "$work/$pool.crush")"
    y=$(echo "$x" | cut -d, -f2)
    x=${x%%,*}
    tag_pre "$x" < "$work/$pool.crush" > "$work/$pool.pre"
    vm1=pf-${pool#kvt-pf-}
    vm2=$vm1-full

    pm_start "$vm1" "$pool" || { kvt_fail "$pool: the guest did not map the image"; return 0; }
    c1=$pm_client
    pm_do "$vm1" write 1 && kvt_settle "$pool" && pm_do "$vm1" check 1 ||
        kvt_fail "$pool: data with every OSD up"
    e0=$(epoch)
    # osd.$x, the primary of these PGs so far, cannot be asked once it is down
    python3 "$KVT_HOME/kvt_ops.py" dump "$pre" > "$work/$pool.ops-up"
    opscheck "$pool" "ops of client $c1 with every OSD up" --client "$c1" \
        --max-epoch "$e0" --k "$k" --zone-size "$zs" --nonprimary "$np" \
        --need direct-np-served:pf=1 --need write:pf=1 \
        "$work/$pool.ops-up" "$work/$pool.pre"

    note down "$x"
    ceph osd set-group noout "osd.$x" > /dev/null
    kvt_osd_down "$x"
    echo "$pool: osd.$x, shard 0 of $pg0, is down"
    wait_for 300 has_pg_temp "$pg0" || kvt_fail "$pool: no pg_temp for $pg0"
    wait_for 300 pf_ready ||
        kvt_fail "$pool: the cluster did not make the primary-first pg_temps this test needs"
    cat "$work/$pool.pf"
    wait_for 300 all_active || echo "$pool: not every PG is active yet"
    e1=$(epoch)

    pm_do "$vm1" epoch "$e1" || kvt_fail "$pool: the guest did not get osdmap $e1"
    pm_do "$vm1" check 1 || kvt_fail "$pool: data written before, read with the pg_temp"
    pm_do "$vm1" write 2 && kvt_settle "$pool" && pm_do "$vm1" check 2 ||
        kvt_fail "$pool: data written and read with the pg_temp"
    pm_do "$vm1" show || true
    pm_end "$vm1" || kvt_fail "$pool: the first guest"

    if pm_start "$vm2" "$pool"; then
        c2=$pm_client
        pm_do "$vm2" check 2 || kvt_fail "$pool: data read from a full map with the pg_temp"
        pm_do "$vm2" write 3 && kvt_settle "$pool" && pm_do "$vm2" check 3 ||
            kvt_fail "$pool: data written and read from a full map with the pg_temp"
        pm_do "$vm2" show || true
    else
        kvt_fail "$pool: the second guest did not map the image"
    fi
    e2=$(epoch)
    python3 "$KVT_HOME/kvt_ops.py" dump "$pre" > "$work/$pool.ops"
    for c in $c1 $c2; do
        opscheck "$pool" "ops of client $c with the pg_temp" --client "$c" \
            --min-epoch "$e1" --max-epoch "$e2" --k "$k" --zone-size "$zs" \
            --nonprimary "$np" --need direct-np-served:pf=1 --need write:pf=1 \
            "$work/$pool.ops" "$work/$pool.temp"
    done

    kvt_osd_up "$x" 300 || kvt_fail "$pool: osd.$x did not come back"
    ceph osd unset-group noout "osd.$x" > /dev/null
    sleep 10
    kvt_wait_clean 900 || kvt_fail "$pool: not clean after osd.$x came back"

    if [ -n "$c2" ] && [ "${KVT_PF_OUT:-1}" = 1 ] && [ "$spec" = "${profiles%% *}" ] &&
       [ "$(kvt_up_osds)" -le "$zs" ]; then
        echo "$pool: no OSD to take the shards of one marked out: that step is skipped"
    elif [ -n "$c2" ] && [ "${KVT_PF_OUT:-1}" = 1 ] && [ "$spec" = "${profiles%% *}" ]; then
        note in "$y"
        ceph osd out "$y" > /dev/null
        echo "$pool: osd.$y, shard 1 of $pg0, is out"
        # shellcheck disable=SC2086
        wait_for 900 moved_off "$y" "$work/$pool.out" "$pool" $names ||
            kvt_fail "$pool: osd.$y still holds shards"
        kvt_wait_clean 900 || kvt_fail "$pool: not clean with osd.$y out"
        e3=$(epoch)
        # shellcheck disable=SC2086
        python3 "$KVT_HOME/kvt_ops.py" map "$pool" $names > "$work/$pool.out"
        tag_has "$y" out < "$work/$pool.crush" > "$work/$pool.ytag"
        tag_like "$work/$pool.ytag" < "$work/$pool.out" > "$work/$pool.out.tagged"
        echo "$pool: $pg0 was $(head -1 "$work/$pool.crush" | cut -d' ' -f4)," \
             "is $(head -1 "$work/$pool.out" | cut -d' ' -f4) with osd.$y out"
        pm_do "$vm2" epoch "$e3" || kvt_fail "$pool: the guest did not get osdmap $e3"
        pm_do "$vm2" check 3 || kvt_fail "$pool: data read with osd.$y out"
        pm_do "$vm2" write 4 && kvt_settle "$pool" && pm_do "$vm2" check 4 ||
            kvt_fail "$pool: data written and read with osd.$y out"
        python3 "$KVT_HOME/kvt_ops.py" dump "$pre" > "$work/$pool.ops-out"
        opscheck "$pool" "ops of client $c2 with osd.$y out" --client "$c2" \
            --min-epoch "$e3" --max-epoch "$(epoch)" --k "$k" --zone-size "$zs" \
            --nonprimary "$np" --need direct-served:out=1 --need write:out=1 \
            "$work/$pool.ops-out" "$work/$pool.out.tagged"
        ceph osd in "$y" > /dev/null
    fi
    [ -z "$c2" ] || pm_end "$vm2" || kvt_fail "$pool: the second guest"
    sleep 10
    kvt_wait_clean 900 || kvt_fail "$pool: not clean at the end"
    rbd rm --no-progress "rbd/$pool" > /dev/null 2>&1 || true
    kvt_pool_rm "$pool"
}

if [ "$(ceph balancer status -f json | python3 -c 'import json, sys; print(json.load(sys.stdin)["active"])')" = True ]; then
    note balancer
    ceph balancer off
fi
kvt_rbd_pool
for spec in $profiles; do
    pf_profile "$spec"
done

kvt_end
