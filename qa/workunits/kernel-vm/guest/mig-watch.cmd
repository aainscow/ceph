# Watch, notify and exclusive lock across a pool migration, guest side.
# Maps SPEC with OPTS and prints MW-CLIENT <gid>.  Three monitors run
# meanwhile: MW-SIZE <MiB> uptime=<t> whenever the device's size changes
# (the kernel learns a new size from the notify that a resize sends to the
# image header's watchers), MW-LINGER uptime=<t> <osd> <pg> <object>
# <register_gen> <state> whenever one of the image's linger requests changes
# (debugfs osdc; the PG is the one the watch is sent to), MW-REQ uptime=<t>
# <tid> <osd> <pool.hash> <epoch> <attempts> <age ms> <ops> for a request
# for the image's header that has been sent more than once or is 250 ms old
# (one that a migration moves, or that waits at its source), and MW-MAP
# with the pool_migration lines of the kernel's map when they change.
# Writes a BLK block at offset 8 KiB of each of OBJS objects, prints
# MW-READY, then until the host sends "stop" (or MAXT seconds pass) goes
# round: checks every block whole and its 4 KiB at offset 4 KiB, writes
# every other block anew, checks all again: MW-CYCLE <n> OK|FAIL.  A librbd
# client of the host writes other objects of the same image meanwhile, so
# that the exclusive lock moves back and forth through notifies.  With
# CHURN=1 another loop writes one 4 KiB block of object 48 over and over
# (MW-CHURN <n> writes at the end), which asks for the lock back at once.
# Prints MW OK|FAIL.
OBJS=${OBJS:-32}
BLK=${BLK:-65536}
MAXT=${MAXT:-3000}

mw_up() { cut -d' ' -f1 /proc/uptime; }
mw_now() { cut -d. -f1 /proc/uptime; }

kc_rbd_map "${SPEC%%/*}" "${SPEC#*/}" "$OPTS" || { echo "MW FAIL map"; return 1; }
dev=$KC_RBD_DEV
echo "MW-CLIENT $(sed 's/^client//' /sys/bus/rbd/devices/$KC_RBD_ID/client_id)"

(
    size= linger= map= req=
    while :; do
        s=$(cat /sys/block/${dev#/dev/}/size 2>/dev/null) || break
        if [ "$s" != "$size" ]; then
            echo "MW-SIZE $((s / 2048)) uptime=$(mw_up)"
            size=$s
        fi
        l=$(awk -F'\t' '/^LINGER REQUESTS/ { l = 1; next } /^BACKOFFS/ { l = 0 }
                l && NF > 8 { print $2, $4, $8, $(NF-3), $NF }' \
                /sys/kernel/debug/ceph/*/osdc 2>/dev/null)
        if [ "$l" != "$linger" ]; then
            echo "$l" | sed "s/^/MW-LINGER uptime=$(mw_up) /"
            linger=$l
        fi
        r=$(awk -F'\t' '/^REQUESTS/ { r = 1; next } /^LINGER REQUESTS/ { r = 0 }
                r && $8 ~ /^rbd_header/ && ($(NF-2) >= 2 || $(NF-1) >= 250) {
                    print $1, $2, $3, $7, $(NF-2), $(NF-1), $NF }' \
                /sys/kernel/debug/ceph/*/osdc 2>/dev/null)
        if [ -n "$r" ] && [ "$r" != "$req" ]; then
            echo "$r" | sed "s/^/MW-REQ uptime=$(mw_up) /"
        fi
        req=$r
        m=$(grep -h '^pool_migration' /sys/kernel/debug/ceph/*/osdmap 2>/dev/null | tr '\n' ';')
        if [ "$m" != "$map" ]; then
            echo "MW-MAP uptime=$(mw_up) $m"
            map=$m
        fi
        sleep 0.5
    done
) &
mwmon=$!

mw_write() {    # <i>
    dd if=/dev/urandom of=/tmp/mw.n.$1 bs="$BLK" count=1 2>/dev/null
    dd if=/tmp/mw.n.$1 of="$dev" bs="$BLK" count=1 seek=$(( $1 * 4194304 + 8192 )) \
        oflag=direct,seek_bytes 2>/dev/null || { echo "MW write $1 failed"; return 1; }
    mv /tmp/mw.n.$1 /tmp/mw.w.$1
}
mw_check() {    # <i>
    o=$(( $1 * 4194304 + 8192 ))
    dd if="$dev" of=/tmp/mw.r bs="$BLK" count=1 skip=$o iflag=direct,skip_bytes 2>/dev/null &&
        cmp -s /tmp/mw.r /tmp/mw.w.$1 || { echo "MW check $1 failed"; return 1; }
    dd if="$dev" of=/tmp/mw.r bs=4096 count=1 skip=$(( o + 4096 )) iflag=direct,skip_bytes 2>/dev/null &&
        dd if=/tmp/mw.w.$1 bs=4096 count=1 skip=1 2>/dev/null | cmp -s - /tmp/mw.r ||
        { echo "MW check $1 (4 KiB) failed"; return 1; }
}

mwfail=0
i=0
while [ $i -lt "$OBJS" ]; do mw_write $i || mwfail=1; i=$((i + 1)); done
echo "MW-READY uptime=$(mw_up)"

(
    c=0
    end=$(( $(mw_now) + MAXT ))
    while [ ! -f /tmp/mw.stop ] && [ "$(mw_now)" -lt $end ]; do
        c=$((c + 1)) cf=0
        i=0; while [ $i -lt "$OBJS" ]; do mw_check $i || cf=1; i=$((i + 1)); done
        i=$((c % 2)); while [ $i -lt "$OBJS" ]; do mw_write $i || cf=1; i=$((i + 2)); done
        i=0; while [ $i -lt "$OBJS" ]; do mw_check $i || cf=1; i=$((i + 1)); done
        if [ $cf = 0 ]; then
            echo "MW-CYCLE $c OK uptime=$(mw_up)"
        else
            echo "MW-CYCLE $c FAIL uptime=$(mw_up)"
            touch /tmp/mw.fail
        fi
    done
) &
mwloop=$!
mwchurn=
if [ "${CHURN:-0}" = 1 ]; then
    (
        n=0
        while [ ! -f /tmp/mw.stop ]; do
            dd if=/dev/zero of="$dev" bs=4096 count=1 seek=$(( 48 * 4194304 )) \
                oflag=direct,seek_bytes 2>/dev/null ||
                { echo "MW churn write failed"; touch /tmp/mw.fail; break; }
            n=$((n + 1))
            sleep 0.02
        done
        echo "MW-CHURN $n writes"
    ) &
    mwchurn=$!
fi
end=$(( $(mw_now) + MAXT ))
while [ "$(mw_now)" -lt $end ]; do
    line=$(kc_wait_host 10) || continue
    [ "$line" = stop ] && break
done
touch /tmp/mw.stop
wait $mwloop
[ -z "$mwchurn" ] || wait $mwchurn
kill $mwmon 2>/dev/null
[ -f /tmp/mw.fail ] && mwfail=1
i=0
while [ $i -lt "$OBJS" ]; do mw_check $i || mwfail=1; i=$((i + 1)); done
kc_rbd_unmap "$KC_RBD_ID" > /dev/null
[ $mwfail = 0 ] && echo "MW OK" || echo "MW FAIL"
[ $mwfail = 0 ]
