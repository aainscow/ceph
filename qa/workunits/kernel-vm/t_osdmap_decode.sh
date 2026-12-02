#!/usr/bin/env bash
# The kernel client decodes the cluster's osdmaps: what its debugfs shows
# equals `ceph osd dump` of the same epoch, for maps with every kind of pool
# and map entry the series adds or touches, from a full map and from
# incrementals.
#
# The cluster gets a replicated pool, an EC pool without optimizations, an
# optimized EC pool (non-primary shards, split_reads), an EC pool over two
# zones (the two CRUSH hosts; the monitors get locations for it), a
# primary_temp, a pg_upmap_primary, a pg_upmap and a pg_upmap_items entry
# on replicated PGs, and a pool that has migrated to a new pool.  A guest
# maps an image on each data pool (one client, crush_location set) and
# prints its debugfs osdmap ("full").  While it stays mapped the host
# splits the replicated pool's PGs, marks down the OSD of shard 0 of an
# optimized EC PG (primary-first pg_temp entries follow) and starts a pool
# migration that the norecover flag holds at its first PG; the guest prints
# the map it built from incrementals ("inc") and a second guest the same
# state from a full map ("inc-full").  Then the migration finishes, the OSD
# comes back and the temp and upmap entries go; the first guest prints its
# map again ("after": migrating_pgs empty again, the entries gone).
#
# kvt_osdmap_cmp.py compares each print with `ceph osd dump <its epoch>` and
# `ceph osd tree <epoch>`: the map flags; per pool the name, type, size,
# min_size, pg_num, pg_num_mask, flags, lfor, read and write tier and the
# migration state (src, target, root, lowest_migrated_pg, migrating_pgs);
# per OSD the state, address, weight, primary affinity and CRUSH locality;
# every pg_temp, primary_temp, pg_upmap, pg_upmap_items and pg_upmap_primary
# entry.  Each print must also hold the entries of its phase.  The guests
# check the data they write, and the OSDs must have got the first phase's
# ops where `ceph osd map` puts them (placement by the kernel's CRUSH).
#
# debugfs does not show a pool's num_zones, non-primary shard set, shard
# mapping, data shard count, stripe width, peering_crush values, tier_of or
# dedup tier, nor the CRUSH rules and tunables: those are checked only by
# behaviour, in t_primary_first.sh, t_ec_direct_read.sh and the read tests.
#
# KVT_OD_ZONES=0 leaves out the pool over zones, which needs exactly two
# CRUSH hosts and three or more monitors, and turns on stretch mode in the
# monitors while it exists.
set -e
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_kernel_has 'DEFINE_CEPH_FEATURE\( *54, *4, *POOL_MIGRATION' ||
    kvt_die "kernel $KVT_SHA cannot follow a pool migration"
kvt_kernel_has pg_upmap_primaries || kvt_die "kernel $KVT_SHA has no pg_upmap_primaries"
kvt_keep_op_history
[ "$KVT_TIMEOUT" -ge 7200 ] || KVT_TIMEOUT=7200

rep=kvt-od-rep ec=kvt-od-ec opt=kvt-od-opt zone=kvt-od-zone
mig=kvt-od-mig migd=kvt-od-migd
nobj=8
work=$KVT_OUT/t_osdmap_decode
state=$KVT_OUT/t_osdmap_decode.state
exp=enable_experimental_unrecoverable_data_corrupting_features

# osdq <python expression of d, the osd dump; a is the other arguments>
osdq() {
    ceph osd dump -f json | python3 -c '
import json, sys
d = json.load(sys.stdin)
a = sys.argv[2:]
print(eval(sys.argv[1]))' "$@"
}
epoch() { osdq 'd["epoch"]'; }
pool_id() { osdq '[p["pool"] for p in d["pools"] if p["pool_name"] == a[0]][0]' "$1"; }
pgacting() {
    ceph pg map "$1" -f json | python3 -c '
import json, sys
print(" ".join(str(o) for o in json.load(sys.stdin)["acting"]))'
}
settled() {     # settled <pgid>: no pg_temp, the PG is where CRUSH and upmaps put it
    [ "$(ceph pg map "$1" -f json | python3 -c '
import json, sys
m = json.load(sys.stdin)
print(m["up"] == m["acting"])')" = True ]
}
wait_for() {    # wait_for <seconds> <command>...
    local end=$(( $(date +%s) + $1 ))
    shift
    until "$@"; do
        [ "$(date +%s)" -lt "$end" ] || return 1
        sleep 2
    done
}
has_pg_temp() { [ "$(osdq 'any(e["pgid"] == a[0] for e in d["pg_temp"])' "$1")" = True ]; }
mig_done() { [ "$(osdq 'any("migration_src" in p for p in d["pools"] if p["pool_name"] == a[0])' "$1")" = False ]; }
mig_held() {
    [ "$(osdq '
any(p.get("migration_target") == t["pool"] and p["migrating_pgs"] not in ("", "[]", "{}")
    for t in d["pools"] if t["pool_name"] == a[0] for p in d["pools"])' "$1")" = True ]
}
pgs_are() {     # pgs_are <pool> <n>: pg_num and pgp_num are n
    [ "$(osdq '
[(p["pg_num"], p["pg_placement_num"]) for p in d["pools"]
 if p["pool_name"] == a[0]][0] == (int(a[1]), int(a[1]))' "$1" "$2")" = True ]
}
crush_hosts() {
    ceph osd tree -f json | python3 -c '
import json, sys
print(" ".join(n["name"] for n in json.load(sys.stdin)["nodes"] if n["type"] == "host"))'
}

# The state file lists what to put back, so that a run that dies is undone
# by the next one.
note() { echo "$*" >> "$state"; }
undo() {
    local lines line what arg
    [ -f "$state" ] || return 0
    mapfile -t lines < <(tac "$state")
    for line in "${lines[@]}"; do
        read -r what arg <<< "$line"
        case $what in
            down) ceph osd unset-group noup,noout "osd.$arg" ;;
            flag) ceph osd unset "$arg" ;;
            balancer) ceph balancer on ;;
            compat) ceph osd set-require-min-compat-client "$arg" ;;
            poolmig) ceph osd unset-require-min-compat-client pool_migration ;;
            config)
                if [ -n "${arg#* =}" ]; then
                    ceph config set mon "${arg%% *}" "${arg#* =}"
                else
                    ceph config rm mon "${arg%% *}"
                fi ;;
        esac > /dev/null 2>&1
    done
    rm -f "$state"
}
cleanup() {
    local i
    set +e
    kvt_vm_kill_all
    for i in $rep $ec $opt $zone; do
        rbd rm --no-progress "rbd/$i" > /dev/null 2>&1
    done
    # a migration target's removal takes its sources along
    for i in $mig $migd $rep $ec $opt $zone; do
        kvt_pool_rm "$i"
    done
    undo
}
trap cleanup EXIT
cleanup
set -e
rm -rf "$work"
mkdir -p "$work"

# The monitors' locations for a pool over the two hosts, as stretch mode
# wants them: some in each host, one elsewhere as the tiebreaker.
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

# od_extract <vm> <tag> <file>: the guest's print between its marks, if the
# console has it whole (the kernel's own lines can cut into it)
od_extract() {
    python3 - "$KVT_OUT/$1/console" "$2" "$3" <<'EOF'
import hashlib, re, sys
con, tag, out = sys.argv[1:]
prefix = 'OSDMAP %s ' % tag
body = end = None
for line in open(con, errors='replace').read().split('\n'):
    if re.search(r'KVT-MARK OSDMAP-BEGIN %s$' % re.escape(tag), line):
        body = []
    elif body is not None and line.startswith(prefix):
        body.append(line[len(prefix):])
    elif body is not None:
        end = re.search(r'KVT-MARK OSDMAP-END %s (\w+) (\d+)$' % re.escape(tag), line)
        if end:
            break
if body is None or end is None:
    sys.exit(1)
data = ''.join(l + '\n' for l in body)
if len(body) != int(end.group(2)) or hashlib.md5(data.encode()).hexdigest() != end.group(1):
    sys.exit(1)
open(out, 'w').write(data)
EOF
}

# od_dump <vm> <tag> <min epoch> [kvt_osdmap_cmp.py options]: have the guest
# print its map at <min epoch> or later and compare it with the cluster's
od_dump() {
    local vm=$1 tag=$2 min=$3 out=$work/$2 try e
    shift 3
    for try in 1 2 3; do
        kvt_vm_send "$vm" "dump $tag.$try $min" || break
        kvt_vm_wait_mark "$vm" "KVT-MARK OSDMAP-END $tag\\.$try " 900 || break
        if od_extract "$vm" "$tag.$try" "$out.txt"; then
            e=$(head -1 "$out.txt" | cut -d' ' -f2)
            echo "$tag: the guest's osdmap is epoch $e"
            if ! ceph osd dump "$e" -f json > "$out.json" ||
               ! ceph osd tree "$e" -f json > "$out.tree.json"; then
                kvt_fail "$tag: no osdmap $e from the monitors"
                return 0
            fi
            python3 "$KVT_HOME/kvt_osdmap_cmp.py" --crush-loc "host:$host0" "$@" \
                "$out.txt" "$out.json" "$out.tree.json" ||
                kvt_fail "$tag: the kernel's osdmap differs from the cluster's"
            return 0
        fi
        echo "$tag: print $try is not whole on the console, once more"
    done
    kvt_fail "$tag: no osdmap print from $vm"
}

objs() {        # objs <prefix>: the image's first $nobj object names
    local i
    for ((i = 0; i < nobj; i++)); do printf '%s.%016x ' "$1" "$i"; done
}

# the settings the entries and the migration need, each put back at the end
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
if [ "$(osdq '"require_pool_migration" in d["flags_set"]')" != True ]; then
    note poolmig
    ceph osd set-require-min-compat-client pool_migration > /dev/null 2>&1 ||
        ceph osd set-require-min-compat-client pool_migration --yes-i-really-mean-it > /dev/null
fi
old=$(ceph config get mon $exp)
case " $old " in
    *poolmigration*|*'*'*) ;;
    *)
        note config "$exp =$old"
        ceph config set mon $exp "${old:+$old }poolmigration" ;;
esac

read -r host0 _ <<< "$(crush_hosts)"
kvt_rbd_pool
kvt_rep_pool $rep 3
ceph osd erasure-code-profile set "kvt-$ec" k=2 m=1 stripe_unit=4096 \
    crush-failure-domain=osd > /dev/null
ceph osd pool create $ec 8 8 erasure "kvt-$ec" > /dev/null
ceph osd pool set $ec allow_ec_overwrites true > /dev/null
ceph osd pool application enable $ec rbd > /dev/null
kvt_ec_pool $opt 2 1
zone_on=
if [ "${KVT_OD_ZONES:-1}" = 1 ] && zones_setup; then
    ceph osd erasure-code-profile set "kvt-$zone" k=2 m=1 stripe_unit=4096 \
        crush-failure-domain=osd > /dev/null
    if ceph osd pool create $zone --pg_num 8 --pgp_num 8 --pool_type erasure \
           --erasure_code_profile "kvt-$zone" --num_zones 2 \
           --zone_failure_domain host --osd_failure_domain osd > /dev/null; then
        ceph osd pool set $zone allow_ec_overwrites true > /dev/null
        ceph osd pool application enable $zone rbd > /dev/null
        zone_on=1
    else
        kvt_fail "the pool over zones could not be made"
    fi
fi
kvt_rep_pool $mig 3
kvt_rep_pool $migd 3
for p in $rep $ec $opt $mig $migd ${zone_on:+$zone}; do
    ceph osd pool set "$p" pg_autoscale_mode off > /dev/null
done
for i in $(seq 16); do
    echo "kvt-od $i" | rados -p $mig put "kvt-od-$i" -
    echo "kvt-od $i" | rados -p $migd put "kvt-od-$i" -
done
specs="rbd/$rep rbd/$ec rbd/$opt"
declare -A prefix
for p in $rep $ec $opt ${zone_on:+$zone}; do
    prefix[$p]=$(kvt_image rbd "$p" 64M "$p")
done
[ -z "$zone_on" ] || specs="$specs rbd/$zone"

# a pool that has migrated: its stub and the pool that took its name
ceph osd pool migrate $migd --pg_num 8 > /dev/null
wait_for 900 mig_done $migd || kvt_fail "the migration of $migd did not finish"
kvt_wait_clean 600

# entries on replicated PGs; the primary_temp not on the OSD that goes
# down later, which would leave the kernel a primary_temp to a down OSD
oid=$(pool_id $opt)
read -r x _ <<< "$(pgacting "$oid.0")"
rid=$(pool_id $rep)
read -r -a a1 <<< "$(pgacting "$rid.1")"
read -r -a a2 <<< "$(pgacting "$rid.2")"
read -r -a a3 <<< "$(pgacting "$rid.3")"
read -r -a a4 <<< "$(pgacting "$rid.4")"
spare=$(for o in $(ceph osd ls); do
            case " ${a3[*]} " in *" $o "*) ;; *) echo "$o" ;; esac
        done | head -1)
ptemp=${a1[1]}
[ "$ptemp" != "$x" ] || ptemp=${a1[2]}
ceph osd primary-temp "$rid.1" "$ptemp" > /dev/null
ceph osd pg-upmap-primary "$rid.2" "${a2[1]}" > /dev/null
ceph osd pg-upmap-items "$rid.3" "${a3[2]}" "$spare" > /dev/null
ceph osd pg-upmap "$rid.4" "${a4[1]}" "${a4[0]}" "${a4[2]}" > /dev/null
sleep 5
wait_for 600 settled "$rid.3" || kvt_fail "$rid.3 did not finish moving to osd.$spare"
kvt_wait_clean 600

for p in "${!prefix[@]}"; do
    # shellcheck disable=SC2046
    python3 "$KVT_HOME/kvt_ops.py" map "$p" $(objs "${prefix[$p]}") > "$work/map-$p"
done
e0=$(epoch)
req=(--require primary_temp --require pg_upmap_primary --require pg_upmap_items
     --require pg_upmap --require migrated --require ec_optimized --require ec_plain
     --require nonprimary)
[ -z "$zone_on" ] || req+=(--require zones)

kvt_vm_start od osdmap-dump.cmd SPECS="$specs" OPTS="crush_location=host:$host0" NOBJ=$nobj
kvt_vm_wait_mark od 'KVT-MARK READY' 600 || { kvt_vm_kill od; exit 1; }
client=$(sed -n 's/.*KVT-MARK CLIENT \([0-9]*\).*/\1/p' "$KVT_OUT/od/console" | head -1)

od_dump od full "$e0" "${req[@]}"

# where the first phase's I/O went: every op where ceph osd map says
efull=$(head -1 "$work/full.txt" 2>/dev/null | cut -d' ' -f2)
for p in "${!prefix[@]}"; do
    # shellcheck disable=SC2046
    python3 "$KVT_HOME/kvt_ops.py" map "$p" $(objs "${prefix[$p]}") > "$work/map-$p.after"
    if ! cmp -s "$work/map-$p" "$work/map-$p.after"; then
        echo "placement on $p not checked: its PGs moved during the first phase"
        continue
    fi
    python3 "$KVT_HOME/kvt_ops.py" dump "${prefix[$p]}" > "$work/ops-$p"
    python3 "$KVT_HOME/kvt_ops.py" check --client "$client" --min-epoch "$e0" \
        --max-epoch "${efull:-$e0}" --no-direct --need write=$nobj --need read=$nobj \
        "$work/ops-$p" "$work/map-$p" ||
        kvt_fail "ops on $p did not all go where the cluster places them"
done

# changes while the guest is mapped: a split, primary-first pg_temps, a
# migration held at its first PG
ceph osd pool set $rep pg_num 16 > /dev/null
wait_for 600 pgs_are $rep 16 || kvt_fail "$rep did not get to 16 PGs"
kvt_wait_clean 600 || kvt_fail "not clean after the split"
read -r x _ <<< "$(pgacting "$oid.0")"
note down "$x"
ceph osd set-group noout "osd.$x" > /dev/null
kvt_osd_down "$x"
echo "osd.$x, shard 0 of $oid.0, is down"
wait_for 300 has_pg_temp "$oid.0" || kvt_fail "no pg_temp for $oid.0 with osd.$x down"
note flag norecover
ceph osd set norecover > /dev/null
ceph osd pool migrate $mig --pg_num 4 > /dev/null
wait_for 120 mig_held $mig || kvt_fail "$mig is not migrating"
e1=$(epoch)
od_dump od inc "$e1" "${req[@]}" --require pg_temp --require migrating --require osd_down

kvt_vm_start od-full osdmap-dump.cmd SPECS="$specs" OPTS="crush_location=host:$host0" NOBJ=$nobj
if kvt_vm_wait_mark od-full 'KVT-MARK READY' 600; then
    od_dump od-full inc-full "$e1" "${req[@]}" --require pg_temp --require migrating \
        --require osd_down
    kvt_vm_send od-full end || true
    kvt_vm_wait od-full || kvt_fail "the second guest's data checks"
else
    kvt_vm_kill od-full
    kvt_fail "the second guest did not map"
fi

# and back: the migration finishes, the OSD returns, the entries go
ceph osd unset norecover > /dev/null
wait_for 900 mig_done $mig || kvt_fail "the migration of $mig did not finish"
kvt_osd_up "$x" 300 || kvt_fail "osd.$x did not come back"
ceph osd unset-group noout "osd.$x" > /dev/null
ceph osd rm-primary-temp "$rid.1" > /dev/null
ceph osd rm-pg-upmap-primary "$rid.2" > /dev/null
ceph osd rm-pg-upmap-items "$rid.3" > /dev/null
ceph osd rm-pg-upmap "$rid.4" > /dev/null
kvt_wait_clean 900 || kvt_fail "not clean after the changes were undone"
e2=$(epoch)
od_dump od after "$e2" --require migrated=2 --require ec_optimized --require ec_plain \
    ${zone_on:+--require zones}
kvt_vm_send od end || true
kvt_vm_wait od || kvt_fail "the guest's data checks"

kvt_end
