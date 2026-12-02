#!/usr/bin/env bash
# Requests in flight are sent again, and to the right OSD, when the osdmap
# changes under them.
#
# Each case holds a request in flight: the OSD it goes to is cut off from
# this node (kvt_osd_cut), so the guest's message never arrives.  The host
# changes the map, and the guest follows the request in debugfs osdc
# (guest/read-ctl.cmd) until it has the epoch of the change.  The OSD the
# request is meant to move to is cut off too where it matters, so that the
# request stays visible there.  Then the OSDs are reachable again: the I/O
# must complete with the right data, and the OSD op histories show where
# the later tries of the request went.
#   acting   optimized EC 4+2 pool: a single-chunk direct read held on its
#            shard's OSD while the OSD of a parity shard goes down (KUnit
#            direct_read_pg_change_test) goes to the primary, without the
#            balance and direct-read flags
#   split    the same read while the pool's pg_num doubles (a PG split)
#   merge    a PG merge step (pg_num 16 -> 15, pgp_num already 15).  It
#            sets the pool's force-resend epoch, and for the PGs that do not
#            merge nothing else changes (force_resend_test): a write held on
#            its primary is sent there again, a direct read held on its
#            shard moves to the primary, and a split read whose sub-read is
#            held completes through the primary while that shard is still
#            cut off
#   upmap    replicated pool: a write held on the primary follows the PG to
#            the primary that pg-upmap-primary gives it
#   pgtemp   the same with a pg_temp that puts another OSD first
# A request that is not sent again stays on its cut-off OSD.  One that only
# shows more attempts on the same OSD counts only if the kernel did not reset
# its session to that OSD meanwhile (it does after 60 s without keepalive
# replies, and that sends the request again too); the merge case takes well
# under that.
set -e
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_keep_op_history

# ---- requests held on cut-off OSDs: guest/read-ctl.cmd and read_targets.py.
# The same in t_read_interval.sh; wanted in lib.sh.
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

# rt_went <label> <gid> <object> <tid> [osd]: the OSDs saw a later try of
# request <tid> without the replica-read flags; given <osd>, there and
# nowhere else
rt_went() {
    local tries
    [ -n "$4" ] || return 0
    tries=$(rt_py ops "$2" "^$3\$" | awk -v t="$4" '$2 == t { print $1, $5, $6 }')
    echo "$1: tries of tid $4 the OSDs saw (osd retry flags): $(echo "$tries" | tr '\n' ';')"
    echo "$tries" | awk -v o="${5:-any}" '(o == "any" || $1 == o) && $2 > 0 &&
            $3 !~ /balance_reads|localize_reads|ec_direct_read/' |
        grep -q . || kvt_fail "$1: no later try of tid $4${5:+ on osd.$5} without the replica-read flags"
    if [ -n "$5" ] && echo "$tries" | awk -v o="$5" '$1 != o && $2 > 0' | grep -q .; then
        kvt_fail "$1: a later try of tid $4 went elsewhere than osd.$5"
    fi
}
# ----

ec=kvt-rr-ec mp=kvt-rr-m rep=kvt-rr-rep
cs=4096 sw=16384
rr_down= rr_upmap= rr_pgtemp= rr_compat=

cleanup() {
    rt_kill_vms
    rt_mend
    if [ -n "$rr_down" ]; then
        ceph osd rm-noout "$rr_down" > /dev/null 2>&1 || true
        kvt_osd_up "$rr_down" || true
    fi
    [ -z "$rr_upmap" ] || ceph osd rm-pg-upmap-primary "$rr_upmap" > /dev/null 2>&1 || true
    [ -z "$rr_pgtemp" ] || ceph osd pg-temp "$rr_pgtemp" > /dev/null 2>&1 || true
    for i in ec m rep; do
        rbd rm --no-progress "rbd/kvt-rr-$i" > /dev/null 2>&1 || true
    done
    for p in $ec $mp $rep; do kvt_pool_rm $p; done
    [ -z "$rr_compat" ] ||
        ceph osd set-require-min-compat-client "$rr_compat" > /dev/null 2>&1 || true
}
trap cleanup EXIT
cleanup
for o in $(ceph osd ls); do kvt_osd_mend "$o"; done
ceph osd rm-noup all > /dev/null 2>&1 || true
ceph osd rm-noout all > /dev/null 2>&1 || true

kvt_rbd_pool
kvt_ec_pool $ec 4 2 $cs rbd 8
kvt_ec_pool $mp 4 2 $cs rbd 16
kvt_rep_pool $rep 3
for p in $ec $mp $rep; do ceph osd pool set $p pg_autoscale_mode off > /dev/null; done
pre_ec=$(kvt_image rbd kvt-rr-ec 256M $ec)
pre_m=$(kvt_image rbd kvt-rr-m 256M $mp)
pre_rep=$(kvt_image rbd kvt-rr-rep 256M $rep)
kvt_wait_clean 600

# wait_pgp <pool> <n>: wait until the pool's pgp_num is <n>
wait_pgp() {
    local end=$(( $(date +%s) + 600 ))
    until [ "$(rt_py pool "$1" pg_placement_num)" = "$2" ]; do
        [ "$(date +%s)" -lt $end ] || kvt_die "$1: pgp_num is not $2 after 600 s"
        sleep 3
    done
}

case_acting() {
    local vm=rr-acting n pg p act s1 x tid= e0 e
    local -a a
    read -r n pg p act <<< "$(rt_py objects $ec "$pre_ec" 0 0)"
    IFS=, read -r -a a <<< "$act"
    s1=${a[1]} x=${a[5]}
    [ "$x" != "$p" ] || x=${a[4]}
    rt_vm $vm
    rt_map $vm rbd/kvt-rr-ec "$pre_ec" read_from_replica=balance
    rt_do $vm write "$n" 0 $sw || kvt_fail "acting: write: $RT_REPLY"
    rt_do $vm read "$n" $cs $cs || kvt_fail "acting: read: $RT_REPLY"
    ceph osd add-noout "$x" > /dev/null
    rt_cut "$p" "$s1"
    if rt_hold $vm a r "$n" $cs $cs "$s1"; then
        tid=$RT_TID
        echo "acting: direct read tid $tid of object $n (pg $pg, acting [$act]) held on osd.$s1; osd.$x goes down"
        rt_watch $vm 600 "$tid"
        e0=$(rt_py epoch)
        rr_down=$x
        kvt_osd_down "$x"
        e=$(rt_until "osd($x)['up'] == 0" "$e0") || e=$e0
        rt_watched $vm "$e"
        rt_judge acting "$tid" "$e" primary "$p" || true
    else
        kvt_fail "acting: the direct read was not held on osd.$s1: $RT_REPLY"
    fi
    rt_mend
    rt_do $vm finish a 600 || kvt_fail "acting: the held read: $RT_REPLY"
    kvt_osd_up "$x" || kvt_fail "acting: osd.$x did not come back"
    ceph osd rm-noout "$x" > /dev/null
    rr_down=
    rt_went acting "$RT_GID" "$(rt_oid "$pre_ec" "$n")" "$tid" "$p"
    rt_vm_end $vm
    kvt_wait_clean 600
}

case_split() {
    local vm=rr-split n pg p act s1 tid= e0 e
    local -a a
    read -r n pg p act <<< "$(rt_py objects $ec "$pre_ec" 1 1)"
    IFS=, read -r -a a <<< "$act"
    s1=${a[1]}
    rt_vm $vm
    rt_map $vm rbd/kvt-rr-ec "$pre_ec" read_from_replica=balance
    rt_do $vm write "$n" 0 $sw || kvt_fail "split: write: $RT_REPLY"
    rt_do $vm read "$n" $cs $cs || kvt_fail "split: read: $RT_REPLY"
    rt_cut "$p" "$s1"
    if rt_hold $vm s r "$n" $cs $cs "$s1"; then
        tid=$RT_TID
        echo "split: direct read tid $tid of object $n (pg $pg, acting [$act]) held on osd.$s1; pg_num 8 -> 16"
        rt_watch $vm 600 "$tid"
        e0=$(rt_py epoch)
        ceph osd pool set $ec pg_num 16 > /dev/null
        e=$(rt_until "pool('$ec')['pg_num'] > 8" "$e0") || e=$e0
        rt_watched $vm "$e"
        rt_judge split "$tid" "$e" primary "$p" || true
    else
        kvt_fail "split: the direct read was not held on osd.$s1: $RT_REPLY"
    fi
    rt_mend
    rt_do $vm finish s 600 || kvt_fail "split: the held read: $RT_REPLY"
    # pgp_num follows and may give the child PG another primary
    rt_went split "$RT_GID" "$(rt_oid "$pre_ec" "$n")" "$tid"
    rt_vm_end $vm
    kvt_wait_clean 600
}

case_merge() {
    local vm=rr-merge places w d s n pg_a pg_c pa pc act_a act_c tw= td= ts= e0 e f
    local -a aa ac
    # pgp_num first: then the merge step itself only sets the force-resend
    # epoch for the PGs that do not merge (all but 7 and f)
    ceph osd pool set $mp pgp_num 15 > /dev/null
    wait_pgp $mp 15
    kvt_wait_clean 600
    places=$(rt_py objects $mp "$pre_m" 0 47)
    # W and D in one PG, S in another whose primary stays reachable
    read -r w d pg_a <<< "$(echo "$places" | awk '$2 !~ /\.(7|f)$/ {
        n[$2]++; o[$2] = o[$2] " " $1; if (n[$2] == 2) { print o[$2], $2; exit } }')"
    [ -n "$pg_a" ] || { kvt_fail "merge: no PG with two of the objects"; return 0; }
    read -r _ _ pa act_a <<< "$(echo "$places" | awk -v n="$w" '$1 == n')"
    IFS=, read -r -a aa <<< "$act_a"
    read -r s pg_c pc act_c <<< "$(echo "$places" | awk -v a="$pg_a" -v x="$pa" -v y="${aa[1]}" '
        $2 !~ /\.(7|f)$/ && $2 != a && $3 != x && $3 != y { print; exit }')"
    [ -n "$s" ] || { kvt_fail "merge: no object for the split read"; return 0; }
    IFS=, read -r -a ac <<< "$act_c"
    rt_vm $vm
    rt_map $vm rbd/kvt-rr-m "$pre_m" read_from_replica=balance
    for n in "$w" "$d" "$s"; do
        rt_do $vm write "$n" 0 $sw || kvt_fail "merge: write: $RT_REPLY"
    done
    rt_do $vm read "$d" $cs $cs || kvt_fail "merge: read: $RT_REPLY"
    rt_do $vm read "$s" 0 $sw || kvt_fail "merge: read: $RT_REPLY"
    rt_cut "$pa" "${aa[1]}" "${ac[1]}"
    if rt_hold $vm w w "$w" 0 $cs "$pa"; then
        tw=$RT_TID
        echo "merge: write tid $tw of object $w (pg $pg_a, acting [$act_a]) held on the primary osd.$pa"
    else
        kvt_fail "merge: the write was not held on osd.$pa: $RT_REPLY"
    fi
    if rt_hold $vm d r "$d" $cs $cs "${aa[1]}"; then
        td=$RT_TID
        echo "merge: direct read tid $td of object $d (pg $pg_a) held on osd.${aa[1]}"
    else
        kvt_fail "merge: the direct read was not held on osd.${aa[1]}: $RT_REPLY"
    fi
    if rt_hold $vm s r "$s" 0 $sw "${ac[1]}"; then
        ts=$RT_TID
        echo "merge: split read of object $s (pg $pg_c, acting [$act_c]): sub-read tid $ts held on osd.${ac[1]}"
    else
        kvt_fail "merge: no sub-read of the split read was held on osd.${ac[1]}: $RT_REPLY"
    fi
    if [ -n "$tw$td$ts" ]; then
        rt_watch $vm 600 $tw $td $ts
        e0=$(rt_py epoch)
        ceph osd pool set $mp pg_num 15 > /dev/null
        e=$(rt_until "pool('$mp')['pg_num_pending'] == 15" "$e0") || e=$e0
        f=$(rt_py when $((e - 1)) "pool('$mp')['last_force_op_resend_prenautilus'] == '$e'" \
            2>/dev/null) || f=
        echo "merge: pg_num_pending 15 at e$e, the force-resend epoch then: ${f:-not e$e}"
        rt_watched $vm "$e"
        [ -z "$tw" ] || rt_judge merge-write "$tw" "$e" same || true
        [ -z "$td" ] || rt_judge merge-direct "$td" "$e" primary "$pa" || true
        [ -z "$ts" ] || rt_judge merge-split "$ts" "$e" gone || true
    fi
    if [ -n "$ts" ]; then
        rt_do $vm finish s 120 ||
            kvt_fail "merge-split: the read did not complete while osd.${ac[1]} was cut off: $RT_REPLY"
    fi
    rt_mend
    rt_do $vm finish w 600 || kvt_fail "merge-write: the held write: $RT_REPLY"
    rt_do $vm finish d 600 || kvt_fail "merge-direct: the held read: $RT_REPLY"
    [ -n "$ts" ] || rt_do $vm finish s 600 || kvt_fail "merge-split: the read: $RT_REPLY"
    rt_went merge-write "$RT_GID" "$(rt_oid "$pre_m" "$w")" "$tw" "$pa"
    rt_went merge-direct "$RT_GID" "$(rt_oid "$pre_m" "$d")" "$td" "$pa"
    if [ -n "$ts" ] && ! rt_py ops "$RT_GID" "^$(rt_oid "$pre_m" "$s")\$" |
            awk -v p="$pc" '$1 == p && $6 !~ /ec_direct_read/ && $7 ~ /read_0~16384/' | grep -q .; then
        kvt_fail "merge-split: the primary osd.$pc saw no plain read of the whole range"
    fi
    rt_vm_end $vm
    kvt_wait_clean 600
}

# move <upmap|pgtemp> <object>: a write held on the replicated pool's
# primary while the PG gets the second OSD of its acting set as primary
move() {
    local label=$1 n=$2 vm=rr-$1 pg p act tid= e0 e key
    local -a a
    read -r n pg p act <<< "$(rt_py objects $rep "$pre_rep" "$n" "$n")"
    IFS=, read -r -a a <<< "$act"
    rt_vm $vm
    rt_map $vm rbd/kvt-rr-rep "$pre_rep"
    rt_do $vm write "$n" 0 $sw || kvt_fail "$label: write: $RT_REPLY"
    rt_cut "$p" "${a[1]}"
    if rt_hold $vm m w "$n" 0 $cs "$p"; then
        tid=$RT_TID
        echo "$label: write tid $tid of object $n (pg $pg, acting [$act]) held on the primary osd.$p; osd.${a[1]} becomes primary"
        rt_watch $vm 600 "$tid"
        e0=$(rt_py epoch)
        if [ "$label" = upmap ]; then
            rr_upmap=$pg
            ceph osd pg-upmap-primary "$pg" "${a[1]}" > /dev/null
            key=pg_upmap_primaries
        else
            rr_pgtemp=$pg
            ceph osd pg-temp "$pg" "${a[1]}" "${a[0]}" "${a[2]}" > /dev/null
            key=pg_temp
        fi
        e=$(rt_until "any(x['pgid'] == '$pg' for x in dump['$key'])" "$e0") || e=$e0
        rt_watched $vm "$e"
        rt_judge "$label" "$tid" "$e" primary "${a[1]}" || true
    else
        kvt_fail "$label: the write was not held on osd.$p: $RT_REPLY"
    fi
    rt_mend
    rt_do $vm finish m 600 || kvt_fail "$label: the held write: $RT_REPLY"
    rt_went "$label" "$RT_GID" "$(rt_oid "$pre_rep" "$n")" "$tid"
    rt_vm_end $vm
}

case_acting
case_split
case_merge

# pg-upmap-primary needs clients of reef or later
c=$(ceph osd get-require-min-compat-client)
case $c in
    jewel|kraken|luminous|mimic|nautilus|octopus|pacific|quincy)
        if ceph osd set-require-min-compat-client reef > /dev/null; then
            rr_compat=$c
        else
            c=
        fi ;;
esac
if [ -n "$c" ]; then
    move upmap 0
    [ -z "$rr_upmap" ] || ceph osd rm-pg-upmap-primary "$rr_upmap" > /dev/null
    rr_upmap=
else
    kvt_fail "upmap: cannot require clients of reef or later for pg-upmap-primary"
fi
move pgtemp 1
[ -z "$rr_pgtemp" ] || ceph osd pg-temp "$rr_pgtemp" > /dev/null 2>&1 || true
rr_pgtemp=
kvt_wait_clean 600

kvt_end
