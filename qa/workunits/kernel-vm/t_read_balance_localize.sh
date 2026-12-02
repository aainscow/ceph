#!/usr/bin/env bash
# Where balanced and localized reads go, on replicated and optimized EC
# pools, with and without zones.
#
# A guest (guest/read-ctl.cmd) maps an image with the options of each step,
# reads ranges of an object and checks the data; the host then reads the
# OSDs' op histories for that client and object.  Before a step reads from
# replicas or shards, the guest writes another object of the same PG twice:
# a replica or shard serves an object only once a later write to the PG has
# told it that the object's write committed (it answers EAGAIN before, and
# the read goes to the primary).
#   ec-primary   optimized EC 2+1 pool, no read_from_replica: reads of chunk 0
#                and chunk 1 are on the primary, none is an EC direct read
#   ec-balance   read_from_replica=balance: each read is a direct read on
#                the OSD of its shard, with that shard in the PG id
#   ec-down      the OSD of shard 1 down (noup): the read of chunk 1 is on the
#                primary and not a direct read
#   ec-tiers     the EC pool with a tier added, balance: on the primary, not
#                direct, no balance flag (the other two tier cases of
#                direct_read_tier_test cannot exist: the monitors refuse an
#                EC pool as a tier or as a dedup base)
#   rep-balance  replicated pool, balance: 24 reads, some on replicas, all
#                with the balance flag
#   rep-tiers, rep-tier, rep-dedup
#                the pool has a tier; it is the overlay's cache pool (proxy
#                mode, so the reads go to the tier); it has a dedup tier: all
#                24 reads on the primary of the pool they go to, without the
#                balance flag
# Over zones: the two hosts go into CRUSH datacenters kvt-dc1 and kvt-dc2
# and an EC 2+1 pool is made with --num_zones 2 (a copy of each shard per
# datacenter):
#   zone-local   read_from_replica=localize,crush_location=datacenter:kvt-dc1:
#                reads of chunk 0, chunk 1 and both (a split read) in every
#                PG are direct reads on kvt-dc1 OSDs only
#   zone-poisoned  the same with read errors injected on the kvt-dc2 copies
#                of the object (but the primary): they are never read
#   zone-lostlocal the kvt-dc1 copy of shard 1 down: the read of chunk 1 and
#                the split read go to the primary, never to the kvt-dc2 copy
#   zone-balance balance, 32 reads of chunk 1: both copies of shard 1 serve
#                some, no other OSD any (both zones are used every time but
#                with probability 2^-31)
# CRUSH, flags and injections are put back at the end.
set -e
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_keep_op_history

# ---- guest/read-ctl.cmd and read_targets.py.  The same in t_read_interval.sh
# and t_read_resend.sh; wanted in lib.sh.
rt_py() { python3 "$KVT_HOME/read_targets.py" "$@"; }
rt_seq=0 RT_REPLY= RT_GID= RT_VMS=

# rt_vm <vm> [secs]: a guest running read-ctl.cmd, ready for commands
rt_vm() {
    RT_VMS="$RT_VMS $1"
    KVT_TIMEOUT=${2:-${KVT_RT_TIMEOUT:-2400}} kvt_vm_start "$1" read-ctl.cmd
    kvt_vm_wait_mark "$1" 'KVT-MARK READY' 600 || kvt_die "$1: the guest did not start"
}

# rt_vm_end <vm>: the guest stops; a failed data check there or a kernel
# report fails the test
rt_vm_end() {
    local rc=0
    kvt_vm_send "$1" "0 quit" || true
    kvt_vm_wait "$1" || rc=$?
    [ "$rc" = 0 ] || kvt_fail "$1: the guest ended with status $rc"
}

# rt_kill_vms: stop the guests that still run (an early exit)
rt_kill_vms() {
    local vm
    for vm in $RT_VMS; do
        ! kvt_vm_running "$vm" || kvt_vm_kill "$vm"
    done
}

# rt_send <vm> <verb> [args]: a command for the guest, number $rt_seq
rt_send() {
    local vm=$1
    shift
    rt_seq=$((rt_seq + 1))
    kvt_vm_send "$vm" "$rt_seq $*"
}

# rt_wait <vm> <seq> [secs]: the guest's answer: its text in RT_REPLY, its
# status returned (125: none)
rt_wait() {
    local line rc
    RT_REPLY=
    kvt_vm_wait_mark "$1" "RT-DONE $2 [0-9]+( |\$)" "${3:-900}" ||
        { RT_REPLY="no answer"; return 125; }
    line=$(grep -aoE "RT-DONE $2 [0-9]+.*" "$KVT_OUT/$1/console" | tail -1)
    line=${line#"RT-DONE $2 "}
    rc=${line%% *}
    RT_REPLY=${line#"$rc"}
    RT_REPLY=${RT_REPLY# }
    return "$rc"
}

rt_do() {
    local vm=$1
    shift
    rt_send "$vm" "$@" && rt_wait "$vm" "$rt_seq"
}

# rt_map <vm> <pool/image> <data object prefix> [opts]: sets RT_GID
rt_map() {
    rt_do "$1" map "$2" "$3" ${4:+"$4"} || kvt_die "$1: map $2: $RT_REPLY"
    RT_GID=$(echo "$RT_REPLY" | sed -n 's/.*client=\([0-9]*\).*/\1/p')
}
# ----

ec=kvt-rbl-ec rep=kvt-rbl-rep dd=kvt-rbl-dd chunkp=kvt-rbl-chunk tier=kvt-rbl-tier
zp=kvt-rbl-zec
down= injected=

cleanup() {
    local h o
    rt_kill_vms
    if [ -n "$down" ]; then
        ceph osd rm-noout "$down" > /dev/null 2>&1 || true
        kvt_osd_up "$down" || true
    fi
    for o in $injected; do
        ceph config rm "osd.$o" bluestore_debug_inject_read_err > /dev/null 2>&1 || true
    done
    ceph osd tier rm-overlay $rep > /dev/null 2>&1 || true
    ceph osd tier rm $rep $tier > /dev/null 2>&1 || true
    ceph osd tier rm $ec $tier > /dev/null 2>&1 || true
    for i in ec rep dd zec; do
        rbd rm --no-progress "rbd/kvt-rbl-$i" > /dev/null 2>&1 || true
    done
    for p in $ec $rep $dd $chunkp $tier $zp; do kvt_pool_rm $p; done
    ceph osd crush rule rm $zp > /dev/null 2>&1 || true
    ceph osd erasure-code-profile rm $zp-k2-m1 > /dev/null 2>&1 || true
    for h in $(rt_py tree | awk '$3 ~ /^kvt-dc[12]$/ { print $2 }' | sort -u); do
        ceph osd crush move "$h" root=default > /dev/null || true
    done
    ceph osd crush rm kvt-dc1 > /dev/null 2>&1 || true
    ceph osd crush rm kvt-dc2 > /dev/null 2>&1 || true
}
trap cleanup EXIT
cleanup

# pairs <pool> <prefix> <last>: "<target> <filler> <pgid> <primary> <acting>"
# for each PG that holds two of the image's objects 0..<last>
pairs() {
    rt_py objects "$1" "$2" 0 "$3" | awk '
        $2 in t && !($2 in done) { print t[$2], $1, $2, $3, $4; done[$2] = 1 }
        !($2 in t) { t[$2] = $1 }'
}

# settle <vm> <stripe> <target> <filler>: write the target's first stripe,
# then the filler's twice, so that every shard and replica may serve the
# target
settle() {
    rt_do "$1" write "$3" 0 "$2" || kvt_fail "write object $3: $RT_REPLY"
    rt_do "$1" write "$4" 0 "$2" || kvt_fail "write object $4: $RT_REPLY"
    rt_do "$1" write "$4" 0 "$2" || kvt_fail "write object $4: $RT_REPLY"
}

# phase <vm> <spec> <prefix> <opts> <obj:off:len>...: map with the options,
# read and check each range, unmap.  Sets gid.
phase() {
    local vm=$1 spec=$2 pre=$3 opts=$4 r
    shift 4
    rt_map "$vm" "$spec" "$pre" "$opts"
    gid=$RT_GID
    for r in "$@"; do
        # shellcheck disable=SC2086
        rt_do "$vm" read ${r//:/ } || kvt_fail "$spec ($opts): read $r: $RT_REPLY"
    done
    rt_do "$vm" unmap || kvt_fail "$spec: unmap: $RT_REPLY"
}

# reads <gid> <prefix> <obj>...: the reads of these objects by client <gid>
# that the OSDs saw, "<osd> <pgid> <flags>"
reads() {
    local gid=$1 pre=$2 re=
    shift 2
    re=$(printf '|%016x' "$@")
    rt_py ops "$gid" "^$pre\\.(${re#|})\$" | awk '$7 ~ /read/ { print $1, $4, $6 }'
}

# show <label> <reads>: print them, one line
show() { echo "$1: reads seen (osd pgid flags): $(echo "$2" | tr '\n' ';')"; }

# only_on <reads> <osds> plain|direct|noreplica|balance <min>: at least <min>
# reads, all on these OSDs and all of the kind: no EC direct read, an EC
# direct read, neither that nor a balanced read, a balanced read
only_on() {
    echo "$1" | awk -v osds=" $2 " -v kind="$3" -v min="$4" '
        NF == 0 { next }
        { n++ }
        !index(osds, " " $1 " ") { bad++ }
        kind == "plain" && $3 ~ /ec_direct_read/ { bad++ }
        kind == "direct" && $3 !~ /ec_direct_read/ { bad++ }
        kind == "noreplica" && $3 ~ /ec_direct_read|balance_reads/ { bad++ }
        kind == "balance" && $3 !~ /balance_reads/ { bad++ }
        END { exit !(n >= min && !bad) }'
}

# on <reads> <osd> [shard]: a read was on the OSD (as that shard, "s1")
on() {
    echo "$1" | awk -v o="$2" -v s="${3:-}" '
        $1 == o && substr($2, length($2) - length(s) + 1) == s { f = 1 }
        END { exit !f }'
}

# repeat <n> <obj:off:len>: the range n times
repeat() { local i; for i in $(seq "$1"); do echo "$2"; done; }

# no_osd_at <pool> <prefix> <obj> <position>: wait until the object's acting
# set has no OSD at the position
no_osd_at() {
    local i
    for i in $(seq 60); do
        rt_py objects "$1" "$2" "$3" "$3" |
            awk -v s=$(($4 + 1)) '{ split($4, x, ","); exit x[s] != -1 }' && return 0
        sleep 2
    done
    kvt_die "position $4 of object $3 of $1 still has an OSD"
}

kvt_rbd_pool
kvt_ec_pool $ec 2 1 4096 rbd 8
kvt_rep_pool $rep 3
kvt_rep_pool $dd 3
kvt_rep_pool $chunkp 3
kvt_rep_pool $tier 3
for p in $ec $rep $dd $chunkp $tier; do ceph osd pool set $p pg_autoscale_mode off > /dev/null; done
pre_ec=$(kvt_image rbd kvt-rbl-ec 64M $ec)
pre_rep=$(kvt_image rbd kvt-rbl-rep 64M $rep)
pre_dd=$(kvt_image rbd kvt-rbl-dd 64M $dd)
kvt_wait_clean 600

# ---- without zones
rt_vm rbl
read -r t f pg p act <<< "$(pairs $ec "$pre_ec" 8 | head -1)"
IFS=, read -r -a a <<< "$act"
echo "EC object $t (filler $f) in pg $pg, acting [$act], primary osd.$p"
rt_map rbl rbd/kvt-rbl-ec "$pre_ec"
settle rbl 8192 "$t" "$f"
rt_do rbl unmap || kvt_fail "unmap: $RT_REPLY"

phase rbl rbd/kvt-rbl-ec "$pre_ec" "" "$t:0:4096" "$t:4096:4096"
r=$(reads "$gid" "$pre_ec" "$t")
show ec-primary "$r"
only_on "$r" "$p" plain 2 ||
    kvt_fail "ec-primary: reads without read_from_replica not all plain reads on the primary osd.$p"

phase rbl rbd/kvt-rbl-ec "$pre_ec" read_from_replica=balance "$t:0:4096" "$t:4096:4096"
r=$(reads "$gid" "$pre_ec" "$t")
show ec-balance "$r"
only_on "$r" "${a[0]} ${a[1]}" direct 2 ||
    kvt_fail "ec-balance: not all reads were direct reads on osd.${a[0]} and osd.${a[1]} (EAGAIN: not settled?)"
on "$r" "${a[0]}" s0 || kvt_fail "ec-balance: chunk 0 not read from osd.${a[0]} as shard 0"
on "$r" "${a[1]}" s1 || kvt_fail "ec-balance: chunk 1 not read from osd.${a[1]} as shard 1"

down=${a[1]}
ceph osd add-noout "$down" > /dev/null
kvt_osd_down "$down"
no_osd_at $ec "$pre_ec" "$t" 1
phase rbl rbd/kvt-rbl-ec "$pre_ec" read_from_replica=balance "$t:4096:4096"
r=$(reads "$gid" "$pre_ec" "$t")
show ec-down "$r"
only_on "$r" "$p" plain 1 ||
    kvt_fail "ec-down: with osd.$down down the read of chunk 1 is not a plain read on the primary osd.$p"
kvt_osd_up "$down"
ceph osd rm-noout "$down" > /dev/null
down=
kvt_wait_clean 600

ceph osd tier add $ec $tier > /dev/null
phase rbl rbd/kvt-rbl-ec "$pre_ec" read_from_replica=balance "$t:0:4096" "$t:4096:4096"
r=$(reads "$gid" "$pre_ec" "$t")
show ec-tiers "$r"
only_on "$r" "$p" noreplica 2 ||
    kvt_fail "ec-tiers: reads of a pool with a tier not all plain reads on the primary osd.$p"
ceph osd tier rm $ec $tier > /dev/null

# rep_check <label> <reads> <primary>: all on the primary, no balance flag
rep_check() {
    show "$1" "$2"
    only_on "$2" "$3" noreplica 24 ||
        kvt_fail "$1: the balanced reads were not all on the primary osd.$3 without the balance flag"
}

read -r t f pg p act <<< "$(pairs $rep "$pre_rep" 8 | head -1)"
echo "replicated object $t (filler $f) in pg $pg, acting [$act], primary osd.$p"
rt_map rbl rbd/kvt-rbl-rep "$pre_rep"
settle rbl 4096 "$t" "$f"
rt_do rbl unmap || kvt_fail "unmap: $RT_REPLY"
mapfile -t rr < <(repeat 24 "$t:0:4096")

phase rbl rbd/kvt-rbl-rep "$pre_rep" read_from_replica=balance "${rr[@]}"
r=$(reads "$gid" "$pre_rep" "$t")
show rep-balance "$r"
only_on "$r" "${act//,/ }" balance 24 ||
    kvt_fail "rep-balance: not all reads were balanced reads on the acting set [$act]"
! only_on "$r" "$p" balance 1 || kvt_fail "rep-balance: no read on a replica"

ceph osd tier add $rep $tier > /dev/null
phase rbl rbd/kvt-rbl-rep "$pre_rep" read_from_replica=balance "${rr[@]}"
rep_check rep-tiers "$(reads "$gid" "$pre_rep" "$t")" "$p"

ceph osd tier cache-mode $tier proxy > /dev/null
ceph osd tier set-overlay $rep $tier > /dev/null
read -r _ _ tp _ <<< "$(rt_py objects $tier "$pre_rep" "$t" "$t")"
tid=$(rt_py pool $tier pool)
phase rbl rbd/kvt-rbl-rep "$pre_rep" read_from_replica=balance "${rr[@]}"
r=$(reads "$gid" "$pre_rep" "$t")
echo "$r" | awk -v p="$tid." 'NF && index($2, p) != 1 { exit 1 }' ||
    kvt_fail "rep-tier: reads went to the base pool, not to the overlay"
rep_check rep-tier "$r" "$tp"
ceph osd tier rm-overlay $rep > /dev/null
ceph osd tier rm $rep $tier > /dev/null

read -r t f pg p act <<< "$(pairs $dd "$pre_dd" 8 | head -1)"
rt_map rbl rbd/kvt-rbl-dd "$pre_dd"
settle rbl 4096 "$t" "$f"
rt_do rbl unmap || kvt_fail "unmap: $RT_REPLY"
ceph osd pool set $dd dedup_tier $chunkp > /dev/null
mapfile -t rr < <(repeat 24 "$t:0:4096")
phase rbl rbd/kvt-rbl-dd "$pre_dd" read_from_replica=balance "${rr[@]}"
rep_check rep-dedup "$(reads "$gid" "$pre_dd" "$t")" "$p"
rt_vm_end rbl

# ---- over zones
hosts=$(rt_py tree | awk '$2 != "-" { print $2 }' | sort -u)
if [ "$(echo "$hosts" | wc -w)" != 2 ]; then
    kvt_fail "zones: two CRUSH hosts wanted, found: ${hosts//$'\n'/ }"
    kvt_end
    exit
fi
set -- $hosts
ceph osd crush add-bucket kvt-dc1 datacenter root=default > /dev/null
ceph osd crush add-bucket kvt-dc2 datacenter root=default > /dev/null
ceph osd crush move "$1" datacenter=kvt-dc1 > /dev/null
ceph osd crush move "$2" datacenter=kvt-dc2 > /dev/null
declare -A dc
while read -r o _ d; do dc[$o]=$d; done < <(rt_py tree)
echo "zones: $1 in kvt-dc1, $2 in kvt-dc2"
if ! ceph osd pool create $zp --pool_type erasure --k 2 --m 1 --num_zones 2 --pg_num 8 \
        --zone_failure_domain datacenter --osd_failure_domain osd; then
    kvt_fail "zones: cannot create an EC pool with --num_zones 2"
    kvt_end
    exit
fi
ceph osd pool set $zp pg_autoscale_mode off > /dev/null
ceph osd pool set $zp allow_ec_overwrites true > /dev/null
ceph osd pool set $zp allow_ec_optimizations true > /dev/null
ceph osd pool application enable $zp rbd > /dev/null
for i in $(seq 60); do
    ceph osd pool ls detail | grep "'$zp'" | grep -q split_reads && break
    sleep 2
done
read -r zsize znz sw < <(rt_py pool $zp size num_zones stripe_width | tr '\n' ' ')
[ "$zsize" = 6 ] && [ "$znz" = 2 ] || kvt_die "zones: $zp has size $zsize over $znz zones"
cs=$((sw / 2))
pre_z=$(kvt_image rbd kvt-rbl-zec 256M $zp)
kvt_wait_clean 600

# dc1zone <acting>: the zone (0 or 1) whose first OSD is in kvt-dc1
dc1zone() {
    local -a x
    IFS=, read -r -a x <<< "$1"
    local o
    for o in "${x[@]:0:3}"; do
        [ "$o" = -1 ] && continue
        [ "${dc[$o]}" = kvt-dc1 ] && { echo 0; return; }
        echo 1
        return
    done
    echo 1
}

rt_vm rbl-zones
zpairs=$(pairs $zp "$pre_z" 40)
[ -n "$zpairs" ] || kvt_die "zones: no two objects in one PG"
echo "zones: objects (target filler pgid primary acting):"
echo "$zpairs"
targets=$(echo "$zpairs" | awk '{ print $1 }')
rt_map rbl-zones rbd/kvt-rbl-zec "$pre_z"
while read -r t f _; do settle rbl-zones "$sw" "$t" "$f"; done <<< "$zpairs"
rt_do rbl-zones unmap || kvt_fail "unmap: $RT_REPLY"

local_opts=read_from_replica=localize,crush_location=datacenter:kvt-dc1
dc1=$(for o in "${!dc[@]}"; do [ "${dc[$o]}" = kvt-dc1 ] && echo "$o"; done | tr '\n' ' ')
# local_check <label> <reads> <minimum>: all direct reads on kvt-dc1 OSDs
local_check() {
    show "$1" "$2"
    only_on "$2" "$dc1" direct "$3" ||
        kvt_fail "$1: localized reads not all direct reads on kvt-dc1 OSDs ($dc1)"
}

rr=()
for t in $targets; do rr+=("$t:0:$cs" "$t:$cs:$cs" "$t:0:$((2 * cs))"); done
phase rbl-zones rbd/kvt-rbl-zec "$pre_z" "$local_opts" "${rr[@]}"
# shellcheck disable=SC2086
local_check zone-local "$(reads "$gid" "$pre_z" $targets)" $(( $(echo $targets | wc -w) * 3 ))

read -r t f pg p act <<< "$(echo "$zpairs" | head -1)"
IFS=, read -r -a a <<< "$act"
zl=$(dc1zone "$act")
zr=$((1 - zl))
obj=$(printf '%s.%016x' "$pre_z" "$t")
echo "zones: object $t pg $pg acting [$act] primary osd.$p; kvt-dc1 holds zone $zl"
for s in $((zr * 3)) $((zr * 3 + 1)) $((zr * 3 + 2)); do
    o=${a[$s]}
    [ "$o" = -1 ] || [ "$o" = "$p" ] && continue
    injected="$injected $o"
    ceph config set "osd.$o" bluestore_debug_inject_read_err true
    ceph tell "osd.$o" injectdataerr $zp "$obj" "$s" || true
done
phase rbl-zones rbd/kvt-rbl-zec "$pre_z" "$local_opts" "$t:0:$cs" "$t:$cs:$cs" "$t:0:$((2 * cs))"
local_check zone-poisoned "$(reads "$gid" "$pre_z" "$t")" 3
for o in $injected; do ceph config rm "osd.$o" bluestore_debug_inject_read_err; done
injected=

down=${a[$((zl * 3 + 1))]} remote=${a[$((zr * 3 + 1))]}
echo "zone-lostlocal: osd.$down (kvt-dc1 copy of shard 1) goes down; osd.$remote holds the kvt-dc2 copy"
ceph osd add-noout "$down" > /dev/null
kvt_osd_down "$down"
no_osd_at $zp "$pre_z" "$t" $((zl * 3 + 1))
read -r _ _ p act <<< "$(rt_py objects $zp "$pre_z" "$t" "$t")"
phase rbl-zones rbd/kvt-rbl-zec "$pre_z" "$local_opts" "$t:$cs:$cs" "$t:0:$((2 * cs))"
r=$(reads "$gid" "$pre_z" "$t")
show zone-lostlocal "$r"
only_on "$r" "$p" plain 2 ||
    kvt_fail "zone-lostlocal: the reads were not plain reads on the primary osd.$p (acting [$act])"
! on "$r" "$remote" || kvt_fail "zone-lostlocal: a read went to osd.$remote, the kvt-dc2 copy of shard 1"
kvt_osd_up "$down"
ceph osd rm-noout "$down" > /dev/null
down=
kvt_wait_clean 600

# the kvt-dc1 copy of shard 1 is back: settled again
rt_map rbl-zones rbd/kvt-rbl-zec "$pre_z"
settle rbl-zones "$sw" "$t" "$f"
rt_do rbl-zones unmap || kvt_fail "unmap: $RT_REPLY"
read -r _ _ p act <<< "$(rt_py objects $zp "$pre_z" "$t" "$t")"
IFS=, read -r -a a <<< "$act"
mapfile -t rr < <(repeat 32 "$t:$cs:$cs")
phase rbl-zones rbd/kvt-rbl-zec "$pre_z" read_from_replica=balance "${rr[@]}"
r=$(reads "$gid" "$pre_z" "$t")
show zone-balance "$r"
only_on "$r" "${a[1]} ${a[4]}" direct 32 ||
    kvt_fail "zone-balance: not all reads were direct reads on the copies of shard 1 (acting [$act])"
for o in "${a[1]}" "${a[4]}"; do
    on "$r" "$o" || kvt_fail "zone-balance: osd.$o (${dc[$o]}), a copy of shard 1, served no read"
done
rt_vm_end rbl-zones

kvt_end
