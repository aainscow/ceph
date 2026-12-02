# Guest side of t_read_*.sh: commands from the host, one at a time.  The host
# sends "<seq> <verb> <args>" (kvt_vm_send); the guest answers with one
# console line "RT-DONE <seq> <rc> <text>", rc 0 when the verb did what it
# was asked.  One image is mapped at a time; each mapping is a new client.
#   map <pool/image> <data object prefix> [opts]
#                       text: client=<gid> dev=<device>
#   unmap
#   write <obj> <off> <len>
#                       random data with O_DIRECT at <off> in object <obj>,
#                       kept here to check reads against
#   read <obj> <off> <len>
#                       O_DIRECT read, compared with what was written
#   start <job> r|w <obj> <off> <len>
#                       the same in the background; returns once the client
#                       has a request in flight for the object.  text: the
#                       object's requests, or "done" if the I/O ended first
#   watch <secs> <tid>...
#                       follow these requests until the host sends a line
#                       "until <epoch>" and the client has had that epoch
#                       for 2 s (or the requests are all gone, or <secs>).
#                       text: "<tid>=<history>@<kicks>" for each: the
#                       request's states as "<epoch>/<state>" joined by ",",
#                       with the epoch the client had when it first saw the
#                       state, and the number of kernel lines about the
#                       session to the request's first OSD being reset
#   finish <job> [secs] wait for the background I/O and check its data
#   quit
# A request is "<tid>:<osd>:<spgid>:<flags>:<attempts>" from debugfs osdc;
# a watch state is "<osd>:<spgid>:<flags>:<attempts>" or "gone".
# Requests are held here on purpose (on OSDs the host cut off), so the
# hung task detector is off.
RT_OBJ=4194304
rt_bad=0
RT_DEV= RT_ID= RT_DBG= RT_PREFIX=
[ -w /proc/sys/kernel/hung_task_timeout_secs ] &&
    echo 0 > /proc/sys/kernel/hung_task_timeout_secs

rt_up() { cut -d. -f1 /proc/uptime; }
rt_oid() { printf '%s.%016x' "$RT_PREFIX" "$1"; }
rt_epoch_now() { sed -n '1s/^epoch \([0-9]*\).*/\1/p' "$RT_DBG/osdmap"; }

# requests in flight for object name $1
rt_reqs_of() {
    awk -F'\t' -v oid="$1" '
        /^LINGER REQUESTS/ { exit }
        NF > 9 && $8 == oid {
            a = ($10 == "P") ? $11 : $10
            o = $2; sub(/^osd/, "", o)
            printf "%s%s:%s:%s:%s:%s", n++ ? " " : "", $1, o, $4, $9, a
        }' "$RT_DBG/osdc"
}

# the state of request $1: "<osd>:<spgid>:<flags>:<attempts>", or nothing
rt_req_state() {
    awk -F'\t' -v tid="$1" '
        /^LINGER REQUESTS/ { exit }
        NF > 9 && $1 == tid {
            a = ($10 == "P") ? $11 : $10
            o = $2; sub(/^osd/, "", o)
            print o ":" $4 ":" $9 ":" a
        }' "$RT_DBG/osdc"
}

# rt_same <obj> <off> <len> <file>: the file holds what was written there
rt_same() {
    [ -f /tmp/rt.o.$1 ] || truncate -s $RT_OBJ /tmp/rt.o.$1
    dd if=/tmp/rt.o.$1 bs="$3" count=1 skip="$2" iflag=skip_bytes 2>/dev/null |
        cmp -s - "$4"
}

# rt_keep <obj> <off> <len> <file>: the file was written there
rt_keep() {
    [ -f /tmp/rt.o.$1 ] || truncate -s $RT_OBJ /tmp/rt.o.$1
    dd if="$4" of=/tmp/rt.o.$1 bs="$3" count=1 seek="$2" oflag=seek_bytes \
        conv=notrunc 2>/dev/null
}

rt_map() {
    kc_rbd_map "${1%%/*}" "${1#*/}" "${3:-}" > /dev/null || { RT_OUT="map failed"; return 1; }
    RT_DEV=$KC_RBD_DEV RT_ID=$KC_RBD_ID RT_PREFIX=$2
    RT_GID=$(sed 's/^client//' "/sys/bus/rbd/devices/$RT_ID/client_id")
    RT_DBG=$(ls -d /sys/kernel/debug/ceph/*.client"$RT_GID")
    RT_OUT="client=$RT_GID dev=$RT_DEV"
}

rt_unmap() {
    kc_rbd_unmap "$RT_ID" > /dev/null || { RT_OUT="unmap failed"; return 1; }
    RT_DEV= RT_ID= RT_DBG=
    RT_OUT=unmapped
}

rt_write() {
    dd if=/dev/urandom of=/tmp/rt.w bs="$3" count=1 2>/dev/null
    dd if=/tmp/rt.w of="$RT_DEV" bs="$3" count=1 seek=$(( $1 * RT_OBJ + $2 )) \
        oflag=direct,seek_bytes 2>/dev/null || { RT_OUT="write error"; return 1; }
    rt_keep "$1" "$2" "$3" /tmp/rt.w
    RT_OUT=written
}

rt_read() {
    dd if="$RT_DEV" of=/tmp/rt.r bs="$3" count=1 skip=$(( $1 * RT_OBJ + $2 )) \
        iflag=direct,skip_bytes 2>/dev/null || { RT_OUT="read error"; return 1; }
    if ! rt_same "$1" "$2" "$3" /tmp/rt.r; then
        rt_bad=$((rt_bad + 1))
        RT_OUT="wrong data"
        return 1
    fi
    RT_OUT=ok
}

rt_start() {
    local j=/tmp/rt.j.$1 o=$(( $3 * RT_OBJ + $4 )) oid end
    rm -f $j.rc
    echo "$2 $3 $4 $5" > $j
    if [ "$2" = w ]; then
        dd if=/dev/urandom of=$j.data bs="$5" count=1 2>/dev/null
        ( dd if=$j.data of="$RT_DEV" bs="$5" count=1 seek=$o \
              oflag=direct,seek_bytes 2>/dev/null; echo $? > $j.rc ) &
    else
        ( dd if="$RT_DEV" of=$j.data bs="$5" count=1 skip=$o \
              iflag=direct,skip_bytes 2>/dev/null; echo $? > $j.rc ) &
    fi
    oid=$(rt_oid "$3")
    end=$(( $(rt_up) + 60 ))
    while [ "$(rt_up)" -lt $end ]; do
        RT_OUT=$(rt_reqs_of "$oid")
        [ -n "$RT_OUT" ] && return 0
        [ -f $j.rc ] && { RT_OUT="done"; return 0; }
        sleep 0.1
    done
    RT_OUT="no request"
    return 1
}

# kernel lines about the session to osd $1 being reset
rt_kicks() { dmesg | grep -cE "osd$1( not responding| \()"; }

rt_watch() {
    local end until=0 reached= line e s t n
    local -A prev hist osd0 k0
    end=$(( $(rt_up) + $1 ))
    shift
    for t in "$@"; do
        s=$(rt_req_state "$t")
        osd0[$t]=${s%%:*}
        k0[$t]=$(rt_kicks "${osd0[$t]:-none}")
    done
    while :; do
        while read -r -t 0.1 -u 9 line; do
            case $line in until\ *) until=${line#until } ;; esac
        done
        n=0
        for t in "$@"; do
            s=$(rt_req_state "$t")
            e=$(rt_epoch_now)
            s=${s:-gone}
            if [ "$s" != "${prev[$t]:-}" ]; then
                hist[$t]="${hist[$t]:-}${hist[$t]:+,}$e/$s"
                prev[$t]=$s
            fi
            [ "$s" = gone ] || n=$((n + 1))
        done
        [ $n = 0 ] && break
        if [ "$until" -gt 0 ] && [ "$(rt_epoch_now)" -ge "$until" ]; then
            reached=${reached:-$(rt_up)}
            [ "$(rt_up)" -ge $((reached + 2)) ] && break
        fi
        [ "$(rt_up)" -lt $end ] || break
    done
    RT_OUT=
    for t in "$@"; do
        n=$(( $(rt_kicks "${osd0[$t]:-none}") - ${k0[$t]} ))
        RT_OUT="$RT_OUT${RT_OUT:+ }$t=${hist[$t]}@$n"
    done
}

rt_finish() {
    local j=/tmp/rt.j.$1 kind obj off len end
    read -r kind obj off len < $j || { RT_OUT="no job $1"; return 1; }
    end=$(( $(rt_up) + ${2:-600} ))
    while [ ! -s $j.rc ]; do
        [ "$(rt_up)" -lt $end ] || { RT_OUT="still in flight"; return 1; }
        sleep 0.2
    done
    [ "$(cat $j.rc)" = 0 ] || { RT_OUT="I/O error"; return 1; }
    if [ "$kind" = w ]; then
        rt_keep "$obj" "$off" "$len" $j.data
        rt_read "$obj" "$off" "$len" || return 1
    elif ! rt_same "$obj" "$off" "$len" $j.data; then
        rt_bad=$((rt_bad + 1))
        RT_OUT="wrong data"
        return 1
    fi
    RT_OUT=ok
}

kc_mark READY
while line=$(kc_wait_host 3600); do
    set -- $line
    case $1 in ''|*[!0-9]*) continue ;; esac
    seq=$1 verb=$2
    shift 2
    RT_OUT=
    case $verb in
        map) rt_map "$@" ;;
        unmap) rt_unmap ;;
        write) rt_write "$@" ;;
        read) rt_read "$@" ;;
        start) rt_start "$@" ;;
        watch) rt_watch "$@" ;;
        finish) rt_finish "$@" ;;
        quit) echo "RT-DONE $seq 0 bye"; break ;;
        *) RT_OUT="unknown verb $verb"; false ;;
    esac
    echo "RT-DONE $seq $? $RT_OUT"
done
[ -n "$RT_ID" ] && kc_rbd_unmap "$RT_ID" > /dev/null
echo "RT-BAD $rt_bad"
[ $rt_bad = 0 ]
