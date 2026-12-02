# I/O on chosen objects of an image, at the host's command.  Maps SPEC with
# OPTS, prints KVT-MARK CLIENT <id> (the client id in the OSDs' op
# descriptions) and KVT-MARK READY, then runs the host's lines
# "<seq> <command> [arg]" and answers each with KVT-MARK DONE <seq> rc=<n>:
#   write <round>  write 64 KiB of round <round>'s pattern at the start of
#                  each object of OBJS (object indices; 4 MiB objects)
#   check <round>  read each object's 64 KiB whole, then in 4 KiB pieces
#                  (one chunk each) and in two pieces that cross a chunk
#                  boundary, and compare with round <round>'s pattern
#   epoch <e>      wait until the client's osdmap epoch is at least <e>
#   show           print the client's pg_temp, primary_temp and upmap lines
#   end            unmap and finish: rc 0 only if every command passed
# The pattern names its object, round and 512-byte sector in each sector,
# so a piece read from the wrong place does not compare equal.
OBJSIZE=${OBJSIZE:-4194304}
fail=0

pm_pat() {      # pm_pat <object> <round>: the 64 KiB pattern on stdout
    _s=0
    while [ $_s -lt 128 ]; do
        printf '%-511s\n' "kvt obj $1 round $2 sector $_s"
        _s=$((_s + 1))
    done
}

pm_read() {     # pm_read <object> <offset in it> <length>: compare with /tmp/pat
    dd if="$KC_RBD_DEV" of=/tmp/got bs="$3" count=1 \
        skip=$(($1 * OBJSIZE + $2)) iflag=direct,skip_bytes 2>/dev/null || return 1
    dd if=/tmp/pat bs="$3" count=1 skip="$2" iflag=skip_bytes 2>/dev/null |
        cmp -s - /tmp/got
}

pm_write() {
    _rc=0
    for _o in $OBJS; do
        pm_pat "$_o" "$1" > /tmp/pat
        dd if=/tmp/pat of="$KC_RBD_DEV" bs=65536 count=1 seek=$((_o * OBJSIZE)) \
            oflag=direct,seek_bytes 2>/dev/null ||
            { echo "PM FAIL write object $_o round $1"; _rc=1; }
    done
    return $_rc
}

pm_check() {
    _rc=0
    for _o in $OBJS; do
        pm_pat "$_o" "$1" > /tmp/pat
        pm_read "$_o" 0 65536 || { echo "PM FAIL object $_o round $1 whole"; _rc=1; }
        _c=0
        while [ $_c -lt 16 ]; do
            pm_read "$_o" $((_c * 4096)) 4096 ||
                { echo "PM FAIL object $_o round $1 chunk $_c"; _rc=1; }
            _c=$((_c + 1))
        done
        pm_read "$_o" 2048 4096 || { echo "PM FAIL object $_o round $1 2048~4096"; _rc=1; }
        pm_read "$_o" 12288 24576 || { echo "PM FAIL object $_o round $1 12288~24576"; _rc=1; }
    done
    return $_rc
}

pm_epoch() {
    _t=0
    while [ "$(head -1 "$dbg/osdmap" | cut -d' ' -f2)" -lt "$1" ]; do
        [ $_t -lt 600 ] || { echo "PM FAIL osdmap epoch $(head -1 "$dbg/osdmap") < $1"; return 1; }
        sleep 1
        _t=$((_t + 1))
    done
    echo "PM epoch $(head -1 "$dbg/osdmap" | cut -d' ' -f2)"
}

kc_rbd_map "${SPEC%%/*}" "${SPEC#*/}" "$OPTS" || { echo "PM FAIL map"; return 1; }
dbg=$(ls -d /sys/kernel/debug/ceph/*/ | head -1)
dbg=${dbg%/}
kc_mark "CLIENT ${dbg##*.client}"
kc_mark READY

while line=$(kc_wait_host 3600); do
    set -- $line
    seq=$1 cmd=$2 arg=$3
    case $cmd in
        write) pm_write "$arg" ;;
        check) pm_check "$arg" ;;
        epoch) pm_epoch "$arg" ;;
        show) grep -E '^(epoch|pg_temp|primary_temp|pg_upmap)' "$dbg/osdmap" | sed 's/^/PM /' ;;
        end) break ;;
        *) echo "PM FAIL unknown command $cmd"; false ;;
    esac
    rc=$?
    [ $rc = 0 ] || fail=1
    kc_mark "DONE $seq rc=$rc"
done
kc_rbd_unmap "$KC_RBD_ID" > /dev/null
[ $fail = 0 ] || kc_dmesg | tail -100
[ $fail = 0 ] && echo "PM OK"
[ $fail = 0 ]
