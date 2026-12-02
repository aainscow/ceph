# Read, check and rewrite loop for the host to change the pool under, guest
# side.  Maps SPEC with OPTS, prints MV-CLIENT <gid>, writes a BLK block of
# random data at offset 8 KiB of each of OBJS objects and prints MV-READY.
# Then WORKERS workers go round their share of the objects until the host
# sends "stop" (or MAXT seconds pass): each reads its block whole (on an
# optimized EC pool under read_from_replica=balance a split read) and the
# 4 KiB at offset 4 KiB in it (one chunk; with 4 KiB chunks and k 2 or 4
# a direct read of a shard other than 0), in turns one or the other first,
# checks both, and every REWRITE-th
# round first writes the block anew; the rewrites also tell the shards that
# earlier writes committed, so that they serve direct reads.  A worker
# pauses PAUSE seconds after each object, so that some reads go out on a map
# the cluster has moved past.  Meanwhile MV-MAP lines show the
# pool_migration lines of the kernel's map (debugfs osdmap) when they
# change, and MV-STUCK lines the requests in flight for more than 30 s
# (debugfs osdc; age in ms is the next to last field).
# Prints MV-WORKER <w> reads <r> writes <n> errors <e> bad <b>, MV-TOTAL
# with the sums and the kernel's "tid N on osdM timeout" lines, MV OK|FAIL.
OBJS=${OBJS:-32}
BLK=${BLK:-65536}
WORKERS=${WORKERS:-4}
PAUSE=${PAUSE:-0.2}
REWRITE=${REWRITE:-4}
MAXT=${MAXT:-3000}

mv_up() { cut -d' ' -f1 /proc/uptime; }
mv_now() { cut -d. -f1 /proc/uptime; }

kc_rbd_map "${SPEC%%/*}" "${SPEC#*/}" "$OPTS" || { echo "MV FAIL map"; return 1; }
dev=$KC_RBD_DEV
echo "MV-CLIENT $(sed 's/^client//' /sys/bus/rbd/devices/$KC_RBD_ID/client_id)"

# the block of object <i> is in /tmp/mv.w.<i>, its md5 and its 4 KiB at
# offset 4 KiB's in /tmp/mv.m.<i>
mv_write() {    # <i>
    dd if=/dev/urandom of=/tmp/mv.n.$1 bs="$BLK" count=1 2>/dev/null
    dd if=/tmp/mv.n.$1 of="$dev" bs="$BLK" count=1 seek=$(( $1 * 4194304 + 8192 )) \
        oflag=direct,seek_bytes 2>/dev/null || return 1
    mv /tmp/mv.n.$1 /tmp/mv.w.$1
    a=$(md5sum < /tmp/mv.w.$1)
    c=$(dd if=/tmp/mv.w.$1 bs=4096 count=1 skip=1 2>/dev/null | md5sum)
    echo "${a%% *} ${c%% *}" > /tmp/mv.m.$1
}
mv_read() {     # <worker> <i> <offset in the block> <length> <md5>: 0, 1 error, 2 bad
    dd if="$dev" of=/tmp/mv.r.$1 bs="$4" count=1 skip=$(( $2 * 4194304 + 8192 + $3 )) \
        iflag=direct,skip_bytes 2>/dev/null || return 1
    got=$(md5sum < /tmp/mv.r.$1)
    [ "${got%% *}" = "$5" ] || return 2
}

i=0
while [ $i -lt "$OBJS" ]; do
    mv_write $i || { echo "MV FAIL write $i"; return 1; }
    i=$((i + 1))
done

mv_worker() {   # <w>: "reads writes errors bad" in /tmp/mv.res.<w>
    w=$1 r=0 n=0 e=0 b=0 round=0
    end=$(( $(mv_now) + MAXT ))
    while [ ! -f /tmp/mv.stop ] && [ "$(mv_now)" -lt $end ]; do
        round=$((round + 1))
        i=$w
        while [ $i -lt "$OBJS" ] && [ ! -f /tmp/mv.stop ]; do
            if [ $((round % REWRITE)) = 0 ]; then
                n=$((n + 1))
                if ! mv_write $i; then
                    e=$((e + 1))
                    [ $e -le 5 ] && echo "MV write error worker $w object $i uptime=$(mv_up)"
                fi
            fi
            read -r sum chunk < /tmp/mv.m.$i
            # the chunk first every other round, so that either kind of
            # read can be the first to find that the object has moved
            if [ $((round % 2)) = 0 ]; then
                reads="0:$BLK:$sum 4096:4096:$chunk"
            else
                reads="4096:4096:$chunk 0:$BLK:$sum"
            fi
            for t in $reads; do
                r=$((r + 1))
                set -- ${t//:/ }
                mv_read $w $i $1 $2 $3
                case $? in
                    1) e=$((e + 1))
                       [ $e -le 5 ] && echo "MV read error worker $w object $i length $2 uptime=$(mv_up)" ;;
                    2) b=$((b + 1))
                       [ $b -le 5 ] && echo "MV bad data worker $w object $i length $2 uptime=$(mv_up)" ;;
                esac
            done
            sleep "$PAUSE"
            i=$((i + WORKERS))
        done
    done
    echo "$r $n $e $b" > /tmp/mv.res.$w
}

(
    last= n=0
    while sleep 1; do
        m=$(grep -h '^pool_migration' /sys/kernel/debug/ceph/*/osdmap 2>/dev/null | tr '\n' ';')
        if [ "$m" != "$last" ]; then
            echo "MV-MAP uptime=$(mv_up) $(grep -h -m1 '^epoch' /sys/kernel/debug/ceph/*/osdmap) $m"
            last=$m
        fi
        n=$((n + 1))
        [ $((n % 5)) = 0 ] || continue
        sed -n '/^REQUESTS/,/^LINGER/p' /sys/kernel/debug/ceph/*/osdc 2>/dev/null |
            awk -F'\t' -v up="$(mv_up)" 'NF > 8 && $(NF-1) + 0 > 30000 { print "MV-STUCK uptime=" up " " $0 }' |
            head -4
    done
) &
mvmon=$!

echo "MV-READY uptime=$(mv_up) objects $OBJS workers $WORKERS pause $PAUSE rewrite $REWRITE"
w=0
mvpids=
while [ $w -lt "$WORKERS" ]; do
    mv_worker $w &
    mvpids="$mvpids $!"
    w=$((w + 1))
done
end=$(( $(mv_now) + MAXT ))
while [ "$(mv_now)" -lt $end ]; do
    line=$(kc_wait_host 10) || continue
    [ "$line" = stop ] && break
done
touch /tmp/mv.stop
wait $mvpids
kill $mvmon 2>/dev/null

mvfail=0
tr=0 tn=0 te=0 tb=0
w=0
while [ $w -lt "$WORKERS" ]; do
    if read -r r n e b < /tmp/mv.res.$w; then
        echo "MV-WORKER $w reads $r writes $n errors $e bad $b"
        tr=$((tr + r)) tn=$((tn + n)) te=$((te + e)) tb=$((tb + b))
    else
        echo "MV-WORKER $w no result"
        mvfail=1
    fi
    w=$((w + 1))
done
to=$(dmesg | grep -c 'tid [0-9]* on osd[0-9]* timeout')
echo "MV-TOTAL reads $tr writes $tn errors $te bad $tb timeouts $to"
kc_rbd_unmap "$KC_RBD_ID" > /dev/null
{ [ $tr -gt 0 ] && [ $te = 0 ] && [ $tb = 0 ] && [ "$to" = 0 ]; } || mvfail=1
[ $mvfail = 0 ] && echo "MV OK" || echo "MV FAIL"
[ $mvfail = 0 ]
