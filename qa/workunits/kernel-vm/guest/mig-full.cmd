# Writes while a pool is full, guest side.  Maps SPEC with OPTS (with
# osd_request_timeout=0, so that a write the kernel holds waits for good),
# writes a BLK block at offset 128 KiB of each of OBJS objects and prints
# MF-READY.  Then one writer per object writes its block anew about once a
# second and reads it back, until the host sends "stop" (or MAXT seconds
# pass): MF-W <object> <n> OK|ERR|BAD uptime=<t> [dd's error], printed when
# the write has ended, so a write that the kernel holds prints nothing until
# it is let go.  A monitor prints MF-FULL uptime=<t> pools <ids> whenever
# the set of pools that the kernel's map flags full changes (debugfs
# osdmap), and every 2 s an MF-PAUSED line for each request that the kernel
# holds (debugfs osdc lines flagged P; the third field is the PG, in the
# pool the request goes to).  At the end every block is read once more and
# compared with the last write that ended well: MF-FINAL <object> OK|BAD
# (a write that failed after it may have landed: UNSURE).  The host judges
# the writes; the guest fails only on wrong data.
OBJS=${OBJS:-16}
BLK=${BLK:-65536}
MAXT=${MAXT:-2400}

mf_up() { cut -d' ' -f1 /proc/uptime; }
mf_now() { cut -d. -f1 /proc/uptime; }

kc_rbd_map "${SPEC%%/*}" "${SPEC#*/}" "$OPTS" || { echo "MF FAIL map"; return 1; }
dev=$KC_RBD_DEV

mf_off() { echo $(( $1 * 4194304 + 131072 )); }
i=0
while [ $i -lt "$OBJS" ]; do
    dd if=/dev/urandom of=/tmp/mf.ok.$i bs="$BLK" count=1 2>/dev/null
    dd if=/tmp/mf.ok.$i of="$dev" bs="$BLK" count=1 seek="$(mf_off $i)" \
        oflag=direct,seek_bytes 2>/dev/null || { echo "MF FAIL fill $i"; return 1; }
    i=$((i + 1))
done

mf_writer() {   # <i>
    i=$1 n=0
    o=$(mf_off $i)
    end=$(( $(mf_now) + MAXT ))
    while [ ! -f /tmp/mf.stop ] && [ "$(mf_now)" -lt $end ]; do
        n=$((n + 1))
        dd if=/dev/urandom of=/tmp/mf.new.$i bs="$BLK" count=1 2>/dev/null
        if msg=$(dd if=/tmp/mf.new.$i of="$dev" bs="$BLK" count=1 seek="$o" \
                oflag=direct,seek_bytes 2>&1); then
            dd if="$dev" of=/tmp/mf.r.$i bs="$BLK" count=1 skip="$o" \
                iflag=direct,skip_bytes 2>/dev/null
            if cmp -s /tmp/mf.r.$i /tmp/mf.new.$i; then
                mv /tmp/mf.new.$i /tmp/mf.ok.$i
                rm -f /tmp/mf.err.$i
                echo "MF-W $i $n OK uptime=$(mf_up)"
            else
                echo "MF-W $i $n BAD uptime=$(mf_up)"
                touch /tmp/mf.bad
            fi
        else
            touch /tmp/mf.err.$i
            echo "MF-W $i $n ERR uptime=$(mf_up) $(echo "$msg" | grep -v -E 'records|copied' | head -1)"
        fi
        sleep 1
    done
}

(
    last=x n=0
    while :; do
        full=$(awk '/^pool / && $2 ~ /^[0-9]+$/ {
                        v = ""
                        for (f = 3; f < NF; f++)
                            if ($f == "flags") { v = $(f + 1); break }
                        sub(/^0x/, "", v)
                        if (index("2367abef", substr(v, length(v), 1))) printf " %s", $2
                    }' /sys/kernel/debug/ceph/*/osdmap 2>/dev/null)
        [ -n "$full" ] || full=" -"
        if [ "$full" != "$last" ]; then
            echo "MF-FULL uptime=$(mf_up) pools$full"
            last=$full
        fi
        n=$((n + 1))
        if [ $((n % 4)) = 0 ]; then
            awk -F'\t' -v up="$(mf_up)" '/^LINGER REQUESTS/ { exit }
                $10 == "P" { print "MF-PAUSED uptime=" up " " $0 }' \
                /sys/kernel/debug/ceph/*/osdc 2>/dev/null
        fi
        sleep 0.5
    done
) &
mfmon=$!

echo "MF-READY uptime=$(mf_up) objects $OBJS"
i=0
mfpids=
while [ $i -lt "$OBJS" ]; do
    mf_writer $i &
    mfpids="$mfpids $!"
    i=$((i + 1))
done
end=$(( $(mf_now) + MAXT ))
while [ "$(mf_now)" -lt $end ]; do
    line=$(kc_wait_host 10) || continue
    [ "$line" = stop ] && break
done
touch /tmp/mf.stop
wait $mfpids
kill $mfmon 2>/dev/null

mffail=0
[ -f /tmp/mf.bad ] && mffail=1
i=0
while [ $i -lt "$OBJS" ]; do
    dd if="$dev" of=/tmp/mf.r.$i bs="$BLK" count=1 skip="$(mf_off $i)" \
        iflag=direct,skip_bytes 2>/dev/null
    if cmp -s /tmp/mf.r.$i /tmp/mf.ok.$i; then
        echo "MF-FINAL $i OK"
    elif [ -f /tmp/mf.err.$i ]; then
        echo "MF-FINAL $i UNSURE"
    else
        echo "MF-FINAL $i BAD"
        mffail=1
    fi
    i=$((i + 1))
done
dmesg | grep -E 'is full or reached quota|osdmap FULL' | tail -3
kc_rbd_unmap "$KC_RBD_ID" > /dev/null
[ $mffail = 0 ] && echo "MF OK" || echo "MF FAIL"
[ $mffail = 0 ]
