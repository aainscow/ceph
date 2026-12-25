#!/usr/bin/env bash
# Reads from replicas and EC shards across interval changes that keep the
# PG's OSDs.  An OSD drops a read that it got as a replica, or as an EC shard,
# in an earlier interval (PG::can_discard_op()), so the client has to send it
# again; a read on the primary is left where it is.
#
# Part 1 is the rig's matrix/interval.sh.  A guest reads and checks its image
# (guest/read-loop.cmd: four readers that pause 250 ms after each object,
# mapped with osd_request_timeout) while the host changes the image's pool
# 16 times, in pairs a second apart:
#   rep-plain    replicated pool, reads from the primary, min_size 2 <-> 1:
#                the control, a primary keeps such reads
#   rep-minsize  the same with read_from_replica=balance
#   rep-stretch  balance; "osd pool stretch set" <-> "unset" over hosts with
#                the pool's own rule, size and min_size, so that only its
#                peering_crush values change
#   ec-minsize   optimized EC 4+2 pool, balance (direct and split reads),
#                min_size 5 <-> 6
# A test passes if no read failed, returned wrong data or timed out.  This
# part is statistical: on the rig a kernel without the fix hung in about one
# change in twelve, so the 16 changes catch it most of the time, not always.
#
# Part 2 checks the rule itself with requests held in flight: the OSD a
# request goes to is cut off from this node (kvt_osd_cut), the host changes
# the pool, and the guest follows the request in debugfs osdc
# (guest/read-ctl.cmd) until it has the new osdmap.  A request that only
# shows more attempts on the same OSD counts only if the kernel did not reset
# its session to that OSD meanwhile (it does after 60 s without keepalive
# replies, and that sends requests again too).
#   rep-replica  a balanced read held on a replica, min_size changes: it is
#                sent again
#   rep-primary  a read held on the primary, min_size changes: left alone
#   rep-stretch  a balanced read held on a replica, stretch set: sent again;
#                rep-stretch-primary: a read held on the primary is not
#   ec-minsize   min_size changes: a direct read held on its shard moves to
#                the primary without the balance and direct-read flags; a
#                split read whose sub-read is held completes through the
#                primary while that shard is still cut off
#   ec-migrate   "osd pool migrate", one PG at a time: a direct read held on
#                its shard when the pool starts migrating is sent to the
#                primary, and so is one held on a shard of PG 0 when PG 0
#                starts (it is the last).  The second is reported and not
#                judged when something else sent the read again first.
# Once the OSDs are reachable again every held read must return the right
# data, and the OSD op histories must show where the direct read went.
set -e
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_keep_op_history

# ---- requests held on cut-off OSDs: guest/read-ctl.cmd and read_targets.py.
# The same in t_read_resend.sh; wanted in lib.sh.
rt_py() { python3 "$KVT_HOME/read_targets.py" "$@"; }
rt_seq=0 RT_CUT= RT_REPLY= RT_GID= RT_TID= RT_VMS=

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

# rt_cut <osd>...: cut this node off from the OSDs, once each
rt_cut() {
    local o
    for o; do
        case " $RT_CUT " in *" $o "*) continue ;; esac
        kvt_osd_cut "$o"
        RT_CUT="$RT_CUT $o"
    done
}

rt_mend() {
    local o
    for o in $RT_CUT; do kvt_osd_mend "$o"; done
    RT_CUT=
}

rt_oid() { printf '%s.%016x' "$1" "$2"; }

# rt_hold <vm> <job> r|w <obj> <off> <len> <osd>: start the I/O in the
# guest; it must be held on osd <osd>.  Sets RT_TID.
rt_hold() {
    local vm=$1 osd=$7 r o
    RT_TID=
    rt_do "$vm" start "$2" "$3" "$4" "$5" "$6" || return 1
    for r in $RT_REPLY; do
        IFS=: read -r RT_TID o _ <<< "$r"
        [ "$o" = "$osd" ] && return 0
    done
    RT_TID=
    return 1
}

# rt_watch <vm> <secs> <tid>...: the guest follows the requests until
# rt_watched <vm> <epoch> names the epoch of the map change; RT_REPLY then
# holds their histories
rt_watch() {
    local vm=$1
    shift
    rt_send "$vm" watch "$@"
    rt_wseq=$rt_seq
}

rt_watched() {
    kvt_vm_send "$1" "until $2" || true
    rt_wait "$1" "$rt_wseq" 2400
}

# rt_judge <label> <tid> <epoch> <want> [osd]: did the request do what is
# wanted when the map changed at <epoch> (read_targets.py judge)
rt_judge() {
    local out rc=0
    out=$(rt_py judge "$RT_REPLY" "$2" "$3" "$4" "${5:--}") || rc=$?
    case $rc in
        0) echo "$1: $out" ;;
        2) kvt_fail "$1: cannot tell: $out" ;;
        *) kvt_fail "$1: $out" ;;
    esac
    return "$rc"
}

# rt_until <expression> <epoch> [secs]: the first osdmap epoch after <epoch>
# for which the expression holds (read_targets.py when), waiting for one
rt_until() {
    local end
    end=$(( $(date +%s) + ${3:-300} ))
    until rt_py when "$2" "$1" 2>/dev/null; do
        [ "$(date +%s)" -lt $end ] || { kvt_log "no osdmap with $1"; return 1; }
        sleep 3
    done
}

# rt_went <label> <gid> <object> <tid> <osd>: the OSDs saw a later try of
# request <tid> on <osd> without the replica-read flags, and none elsewhere
rt_went() {
    local tries
    [ -n "$4" ] || return 0
    tries=$(rt_py ops "$2" "^$3\$" | awk -v t="$4" '$2 == t { print $1, $5, $6 }')
    echo "$1: tries of tid $4 the OSDs saw (osd retry flags): $(echo "$tries" | tr '\n' ';')"
    echo "$tries" | awk -v o="$5" '$1 == o && $2 > 0 && $3 !~ /balance_reads|localize_reads|ec_direct_read/' |
        grep -q . || kvt_fail "$1: osd.$5 saw no later try of tid $4 without the replica-read flags"
    if echo "$tries" | awk -v o="$5" '$1 != o && $2 > 0' | grep -q .; then
        kvt_fail "$1: a later try of tid $4 went elsewhere than osd.$5"
    fi
}
# ----

rp=kvt-ri-rep ep=kvt-ri-ec mg=kvt-ri-mig
toggles=${KVT_RI_TOGGLES:-16}
gap=${KVT_RI_GAP:-5}
rto=${KVT_RI_REQUEST_TIMEOUT:-40}
secs=$(( toggles * gap + rto + 30 ))
set_exp= set_mig=

migrating() {
    ceph osd pool ls detail -f json | python3 -c '
import json, sys
p = [p for p in json.load(sys.stdin) if p["pool_name"] == sys.argv[1]]
sys.exit(0 if p and "migration_src" in p[0] else 1)' $mg
}

cleanup() {
    rt_kill_vms
    rt_mend
    rbd rm --no-progress rbd/kvt-ri-rep > /dev/null 2>&1 || true
    rbd rm --no-progress rbd/kvt-ri-ec > /dev/null 2>&1 || true
    rbd rm --no-progress rbd/kvt-ri-mig > /dev/null 2>&1 || true
    for p in $(ceph osd pool ls); do
        case $p in "$rp"|"$ep"|"$mg"|.migrate*) kvt_pool_rm "$p" ;; esac
    done
    ceph osd erasure-code-profile rm kvt-$mg > /dev/null 2>&1 || true
    ceph config rm mon mon_pool_migration_max_pg_ratio > /dev/null 2>&1 || true
    if [ -n "$set_exp" ]; then
        ceph config rm mon enable_experimental_unrecoverable_data_corrupting_features \
            > /dev/null 2>&1 || true
    fi
    if [ -n "$set_mig" ]; then
        ceph osd unset-require-min-compat-client pool_migration > /dev/null 2>&1 || true
    fi
}
trap cleanup EXIT
cleanup
for o in $(ceph osd ls); do kvt_osd_mend "$o"; done

kvt_rbd_pool
kvt_rep_pool $rp 3
ceph osd pool set $rp pg_autoscale_mode off > /dev/null
kvt_ec_pool $ep 4 2 4096 rbd 32
ceph osd pool set $ep pg_autoscale_mode off > /dev/null
pre_rep=$(kvt_image rbd kvt-ri-rep 256M $rp)
pre_ec=$(kvt_image rbd kvt-ri-ec 256M $ep)
read -r rep_size rep_min < <(rt_py pool $rp size min_size | tr '\n' ' ')
read -r ec_size ec_min < <(rt_py pool $ep size min_size | tr '\n' ' ')
if [ "$rep_min" -gt 1 ]; then rep_alt=$((rep_min - 1)); else rep_alt=$((rep_min + 1)); fi
if [ "$ec_min" -lt "$ec_size" ]; then ec_alt=$((ec_min + 1)); else ec_alt=$((ec_min - 1)); fi
rule=$(ceph osd pool get $rp crush_rule | sed -n 's/^crush_rule: //p')
echo "$rp: size $rep_size min_size $rep_min <-> $rep_alt, rule $rule; $ep: size $ec_size min_size $ec_min <-> $ec_alt"
kvt_wait_clean 600

# change_<kind> 1|0: the pool changed, or as it was
change_rep() { ceph osd pool set $rp min_size "$([ "$1" = 1 ] && echo $rep_alt || echo $rep_min)" > /dev/null; }
change_ec() { ceph osd pool set $ep min_size "$([ "$1" = 1 ] && echo $ec_alt || echo $ec_min)" > /dev/null; }
change_stretch() {
    if [ "$1" = 1 ]; then
        ceph osd pool stretch set $rp 1 1 host "$rule" "$rep_size" "$rep_min"
    else
        ceph osd pool stretch unset $rp "$rule" "$rep_size" "$rep_min"
    fi > /dev/null
}
# changed_<kind> <epoch>: the epoch of the change made after <epoch>
changed_rep() { rt_until "pool('$rp')['min_size'] == $rep_alt" "$1"; }
changed_ec() { rt_until "pool('$ep')['min_size'] == $ec_alt" "$1"; }
changed_stretch() { rt_until "pool('$rp')['peering_crush_bucket_count'] == 1" "$1"; }

# stretching the replicated pool must work here and change nothing but its
# peering_crush values
stretch=1
if change_stretch 1; then
    s=$(rt_py pool $rp size min_size crush_rule peering_crush_bucket_count | tr '\n' ' ')
    change_stretch 0 || kvt_die "osd pool stretch unset failed"
    echo "stretched $rp: size, min_size, rule, peering_crush_bucket_count: $s"
    [ "$s" = "$rep_size $rep_min $(rt_py pool $rp crush_rule) 1 " ] ||
        { kvt_fail "osd pool stretch set changed more than peering_crush: $s"; stretch=0; }
else
    kvt_fail "osd pool stretch set does not work on $rp"
    stretch=0
fi
kvt_wait_clean 600

# ---- part 1: no read hangs

# loop <test> <image> <opts> <change function>
loop() {
    local vm=ri-$1 rc=0 i tot n e b t
    RT_VMS="$RT_VMS $vm"
    kvt_vm_start "$vm" read-loop.cmd SPEC="rbd/$2" OPTS="$3${3:+,}osd_request_timeout=$rto" \
        SECS=$secs
    if ! kvt_vm_wait_mark "$vm" 'KVT-MARK READY' 600; then
        kvt_vm_wait "$vm" || true
        kvt_fail "$1: the guest did not start reading"
        return 0
    fi
    for i in $(seq "$toggles"); do
        "$4" $((i % 2)) || kvt_fail "$1: change $i failed"
        if [ $((i % 2)) = 1 ]; then sleep 1; else sleep "$gap"; fi
    done
    [ $((toggles % 2)) = 0 ] || "$4" 0
    kvt_vm_wait "$vm" || rc=$?
    tot=$(grep -aoE 'RL-TOTAL .*' "$KVT_OUT/$vm/console" | tail -1)
    grep -aE 'RL-(STUCK|READER)|RL (read error|bad data)' "$KVT_OUT/$vm/console" | head -8 || true
    echo "$1: $tot (guest status $rc)"
    read -r _ _ n _ e _ b _ t _ <<< "$tot"
    if [ "${n:-0}" = 0 ]; then
        kvt_fail "$1: no reads"
    elif [ "$b" != 0 ]; then
        kvt_fail "$1: $b reads returned wrong data"
    elif [ "$e" != 0 ] || [ "$t" != 0 ]; then
        kvt_fail "$1: reads hung: $e failed, $t requests timed out"
    elif [ "$rc" != 0 ]; then
        kvt_fail "$1: the guest ended with status $rc"
    fi
}

loop rep-plain kvt-ri-rep "" change_rep
loop rep-minsize kvt-ri-rep read_from_replica=balance change_rep
[ $stretch = 0 ] || loop rep-stretch kvt-ri-rep read_from_replica=balance change_stretch
loop ec-minsize kvt-ri-ec read_from_replica=balance change_ec
kvt_wait_clean 600

# ---- part 2: held requests

# hold_replica <label> <kind>: a balanced read held on a replica is sent
# again when the pool changes
hold_replica() {
    local vm=ri-h-$1 n pg p act tid o i e0 e job=
    local -a a
    rt_vm "$vm"
    rt_map "$vm" rbd/kvt-ri-rep "$pre_rep" read_from_replica=balance
    read -r n pg p act <<< "$(rt_py objects $rp "$pre_rep" 0 0)"
    IFS=, read -r -a a <<< "$act"
    rt_do "$vm" write "$n" 0 4096 || kvt_fail "$1: write: $RT_REPLY"
    for i in 1 2 3 4 5 6; do
        rt_do "$vm" read "$n" 0 4096 || kvt_fail "$1: read: $RT_REPLY"
    done
    rt_cut "${a[1]}" "${a[2]}"
    # a balanced read picks a copy at random: until one is held on a replica
    for i in $(seq 20); do
        rt_do "$vm" start "r$i" r "$n" 0 4096 || break
        IFS=: read -r tid o _ <<< "${RT_REPLY%% *}"
        if [ "$o" = "${a[1]}" ] || [ "$o" = "${a[2]}" ]; then
            job=r$i
            break
        fi
        rt_do "$vm" finish "r$i" 120 || kvt_fail "$1: a read from the primary: $RT_REPLY"
    done
    if [ -n "$job" ]; then
        echo "$1: balanced read tid $tid of object $n (pg $pg, acting [$act]) held on replica osd.$o"
        rt_watch "$vm" 600 "$tid"
        e0=$(rt_py epoch)
        "change_$2" 1
        e=$("changed_$2" "$e0") || e=$e0
        rt_watched "$vm" "$e"
        rt_judge "$1" "$tid" "$e" resend || true
    else
        kvt_fail "$1: no balanced read was held on a replica: $RT_REPLY"
    fi
    rt_mend
    "change_$2" 0
    [ -z "$job" ] || rt_do "$vm" finish "$job" 600 || kvt_fail "$1: the held read: $RT_REPLY"
    rt_vm_end "$vm"
}

# hold_primary <label> <kind>: a read held on the primary is not sent again
# when the pool changes
hold_primary() {
    local vm=ri-h-$1 n pg p act tid e0 e
    rt_vm "$vm"
    rt_map "$vm" rbd/kvt-ri-rep "$pre_rep"
    read -r n pg p act <<< "$(rt_py objects $rp "$pre_rep" 1 1)"
    rt_do "$vm" write "$n" 0 4096 || kvt_fail "$1: write: $RT_REPLY"
    rt_cut "$p"
    if rt_hold "$vm" p r "$n" 0 4096 "$p"; then
        tid=$RT_TID
        echo "$1: read tid $tid of object $n (pg $pg, acting [$act]) held on the primary osd.$p"
        rt_watch "$vm" 600 "$tid"
        e0=$(rt_py epoch)
        "change_$2" 1
        e=$("changed_$2" "$e0") || e=$e0
        rt_watched "$vm" "$e"
        rt_judge "$1" "$tid" "$e" stay || true
    else
        kvt_fail "$1: the read was not held on osd.$p: $RT_REPLY"
    fi
    rt_mend
    "change_$2" 0
    rt_do "$vm" finish p 600 || kvt_fail "$1: the held read: $RT_REPLY"
    rt_vm_end "$vm"
}

# min_size of the EC pool changes under a held direct read and a split read
# whose sub-read is held
hold_ec() {
    local vm=ri-h-ec-minsize d s pg_d pg_s pd ps act_d act_s td= ts= e0 e
    local -a ad as
    read -r d pg_d pd act_d <<< "$(rt_py objects $ep "$pre_ec" 0 0)"
    IFS=, read -r -a ad <<< "$act_d"
    read -r s pg_s ps act_s <<< "$(rt_py objects $ep "$pre_ec" 1 15 |
        awk -v x="$pd" -v y="${ad[1]}" '$3 != x && $3 != y { print; exit }')"
    [ -n "$s" ] || { kvt_fail "ec-minsize: no object with a primary other than osd.$pd and osd.${ad[1]}"; return 0; }
    IFS=, read -r -a as <<< "$act_s"
    rt_vm $vm
    rt_map $vm rbd/kvt-ri-ec "$pre_ec" read_from_replica=balance
    rt_do $vm write "$d" 0 16384 || kvt_fail "ec-minsize: write: $RT_REPLY"
    rt_do $vm write "$s" 0 16384 || kvt_fail "ec-minsize: write: $RT_REPLY"
    rt_do $vm read "$d" 4096 4096 || kvt_fail "ec-minsize: read: $RT_REPLY"
    rt_do $vm read "$s" 0 16384 || kvt_fail "ec-minsize: read: $RT_REPLY"
    rt_cut "$pd" "${ad[1]}" "${as[1]}"
    if rt_hold $vm d r "$d" 4096 4096 "${ad[1]}"; then
        td=$RT_TID
        echo "ec-minsize: direct read tid $td of object $d (pg $pg_d, acting [$act_d]) held on osd.${ad[1]}"
    else
        kvt_fail "ec-minsize: the direct read was not held on osd.${ad[1]}: $RT_REPLY"
    fi
    if rt_hold $vm s r "$s" 0 16384 "${as[1]}"; then
        ts=$RT_TID
        echo "ec-minsize: split read of object $s (pg $pg_s, acting [$act_s]): sub-read tid $ts held on osd.${as[1]}"
    else
        kvt_fail "ec-minsize: no sub-read of the split read was held on osd.${as[1]}: $RT_REPLY"
    fi
    if [ -n "$td$ts" ]; then
        rt_watch $vm 600 $td $ts
        e0=$(rt_py epoch)
        change_ec 1
        e=$(changed_ec "$e0") || e=$e0
        rt_watched $vm "$e"
        [ -z "$td" ] || rt_judge ec-direct "$td" "$e" primary "$pd" || true
        [ -z "$ts" ] || rt_judge ec-split "$ts" "$e" gone || true
    fi
    if [ -n "$ts" ]; then
        rt_do $vm finish s 120 ||
            kvt_fail "ec-split: the read did not complete while osd.${as[1]} was cut off: $RT_REPLY"
    fi
    rt_mend
    change_ec 0
    rt_do $vm finish d 600 || kvt_fail "ec-direct: the held read: $RT_REPLY"
    [ -n "$ts" ] || rt_do $vm finish s 600 || kvt_fail "ec-split: the read: $RT_REPLY"
    rt_went ec-direct "$RT_GID" "$(rt_oid "$pre_ec" "$d")" "$td" "$pd"
    if [ -n "$ts" ] && ! rt_py ops "$RT_GID" "^$(rt_oid "$pre_ec" "$s")\$" |
            awk -v p="$ps" '$1 == p && $6 !~ /ec_direct_read/ && $7 ~ /read_0~16384/' | grep -q .; then
        kvt_fail "ec-split: the primary osd.$ps saw no plain read of the whole range"
    fi
    rt_vm_end $vm
}

# the pool starts migrating under a held direct read; later PG 0 does
hold_migrate() {
    local vm=ri-h-ec-migrate pre id a b pg_a pg_b act_a act_b ta= tb= e0 e note= rc out
    local -a aa ab
    if [ -z "$(ceph config get mon enable_experimental_unrecoverable_data_corrupting_features)" ]; then
        ceph config set mon enable_experimental_unrecoverable_data_corrupting_features poolmigration
        set_exp=1
    fi
    if ceph osd set-require-min-compat-client pool_migration 2>&1 | grep -q '^set'; then
        set_mig=1
    fi
    ceph config set mon mon_pool_migration_max_pg_ratio 0
    kvt_ec_pool $mg 2 1 4096 rbd 8
    ceph osd pool set $mg pg_autoscale_mode off > /dev/null
    id=$(rt_py pool $mg pool)
    pre=$(kvt_image rbd kvt-ri-mig 256M $mg)
    # objects that make each PG take a while to migrate
    rados -p $mg bench "${KVT_RI_FILL_SECS:-30}" write -b 4096 -t 16 --no-cleanup > /dev/null
    kvt_wait_clean 600
    # A not in the PG that migrates first (the highest), B in PG 0, the last
    read -r a pg_a _ act_a <<< "$(rt_py objects $mg "$pre" 0 31 |
        awk -v id="$id" '$2 != id ".7" && $2 != id ".0" { print; exit }')"
    IFS=, read -r -a aa <<< "$act_a"
    read -r b pg_b _ act_b <<< "$(rt_py objects $mg "$pre" 0 63 |
        awk -v id="$id" -v x="${aa[1]}" '$2 == id ".0" && $3 != x { print; exit }')"
    if [ -z "$a" ] || [ -z "$b" ]; then
        kvt_fail "ec-migrate: no objects in the PGs wanted"
        return 0
    fi
    IFS=, read -r -a ab <<< "$act_b"
    rt_vm $vm 4800
    rt_map $vm rbd/kvt-ri-mig "$pre" read_from_replica=balance
    rt_do $vm write "$a" 0 8192 || kvt_fail "ec-migrate: write: $RT_REPLY"
    rt_do $vm write "$b" 0 8192 || kvt_fail "ec-migrate: write: $RT_REPLY"
    rt_do $vm read "$a" 4096 4096 || kvt_fail "ec-migrate: read: $RT_REPLY"
    rt_do $vm read "$b" 4096 4096 || kvt_fail "ec-migrate: read: $RT_REPLY"
    rt_cut "${aa[1]}"
    if rt_hold $vm a r "$a" 4096 4096 "${aa[1]}"; then
        ta=$RT_TID
        echo "ec-migrate: direct read tid $ta of object $a (pg $pg_a, acting [$act_a]) held on osd.${aa[1]}"
        rt_watch $vm 600 "$ta"
    else
        kvt_fail "ec-migrate: the direct read was not held on osd.${aa[1]}: $RT_REPLY"
    fi
    e0=$(rt_py epoch)
    if ! ceph osd pool migrate $mg --pg_num 8; then
        kvt_fail "ec-migrate: osd pool migrate failed"
        rt_mend
        [ -z "$ta" ] || rt_watched $vm "$e0"
        rt_do $vm finish a 600 || kvt_fail "ec-migrate: the read: $RT_REPLY"
        rt_vm_end $vm
        return 0
    fi
    e=$(rt_until "'.' in str(pool($id)['migrating_pgs'])" "$e0") || e=$e0
    echo "ec-migrate: pool $id started migrating at e$e"
    if [ -n "$ta" ]; then
        rt_watched $vm "$e"
        rt_judge ec-migrate-pool "$ta" "$e" gone || true
        [ "$(rt_py when $((e - 1)) "pool($id)['last_force_op_resend_prenautilus'] == '$e'" 2>/dev/null)" != "$e" ] ||
            echo "ec-migrate-pool: NOTE the monitors forced a resend at e$e too"
    fi
    rt_mend
    rt_do $vm finish a 600 || kvt_fail "ec-migrate-pool: the held read: $RT_REPLY"
    if [ "$(rt_py pool $id lowest_migrated_pg)" = 0 ]; then
        note="PG 0 started migrating before a read of it could be held"
    else
        rt_cut "${ab[1]}"
        if rt_hold $vm b r "$b" 4096 4096 "${ab[1]}"; then
            tb=$RT_TID
            echo "ec-migrate: direct read tid $tb of object $b (pg $pg_b, acting [$act_b]) held on osd.${ab[1]}"
            rt_watch $vm 3600 "$tb"
            e0=$(rt_py epoch)
            e=$(rt_until "pool($id)['lowest_migrated_pg'] == 0" "$e0" 3000) || e=
            rt_watched $vm "${e:-$e0}"
            rc=0
            [ -z "$e" ] || out=$(rt_py judge "$RT_REPLY" "$tb" "$e" gone) || rc=$?
            if [ -z "$e" ]; then
                note="PG 0 did not start migrating"
            elif [ $rc = 2 ]; then
                note=$out
            else
                echo "ec-migrate: PG 0 started migrating at e$e"
                rt_judge ec-migrate-pg "$tb" "$e" gone || true
            fi
        else
            kvt_fail "ec-migrate: the direct read was not held on osd.${ab[1]}: $RT_REPLY"
        fi
        rt_mend
        rt_do $vm finish b 600 || kvt_fail "ec-migrate-pg: the held read: $RT_REPLY"
    fi
    [ -z "$note" ] || echo "ec-migrate-pg: NOTE not judged: $note"
    rt_vm_end $vm
    e=$(( $(date +%s) + ${KVT_RI_MIG_TIMEOUT:-1800} ))
    while migrating; do
        [ "$(date +%s)" -lt $e ] || { kvt_fail "ec-migrate: the migration did not finish"; break; }
        sleep 5
    done
}

hold_replica rep-replica rep
hold_primary rep-primary rep
if [ $stretch = 1 ]; then
    hold_replica rep-stretch stretch
    hold_primary rep-stretch-primary stretch
fi
hold_ec
hold_migrate

kvt_end
