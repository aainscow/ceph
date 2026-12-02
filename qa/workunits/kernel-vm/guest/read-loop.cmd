# Reads across interval changes, guest side (the rig's interval-loop.cmd).
# Maps SPEC with OPTS (which should hold osd_request_timeout), writes a BLK
# block of random data into each of OBJS objects (spread over the PGs) and
# prints KVT-MARK READY.  Then READERS readers go round the objects for SECS
# seconds, reading each block whole and its first 4 KiB (on an optimized EC
# pool under balance: a split read and a single-chunk direct read) and
# checking both, while the host changes the pool so that its PGs start new
# intervals on the OSDs they had.  A read that its OSD dropped and the
# client did not send again fails when osd_request_timeout runs out.
# PAUSE: seconds each reader waits after an object (default 0.25).  A client
# that reads without a pause hears of a new osdmap from the first OSD it
# talks to, before the PGs have moved on, and almost never has a read
# dropped; one that pauses sends its next read with the old epoch to a PG
# that is in the new interval already.
# Every 5 s the requests in flight for more than 10 s are printed (RL-STUCK
# and the request's osdc line).
# Prints RL-READER <r> reads <n> errors <e> bad <b> for each reader, then
# RL-TOTAL with the sums and the kernel's "tid N on osdM timeout" lines, and
# RL OK|FAIL.
OBJS=${OBJS:-32}
BLK=${BLK:-65536}
SECS=${SECS:-120}
READERS=${READERS:-4}
PAUSE=${PAUSE:-0.25}

kc_rbd_map "${SPEC%%/*}" "${SPEC#*/}" "$OPTS" || { echo "RL FAIL map"; return 1; }
dev=$KC_RBD_DEV

i=0
while [ $i -lt "$OBJS" ]; do
    o=$(( i * 4194304 + 8192 ))
    dd if=/dev/urandom of=/tmp/rl.w bs="$BLK" count=1 2>/dev/null
    dd if=/tmp/rl.w of="$dev" bs="$BLK" count=1 seek="$o" oflag=direct,seek_bytes \
        2>/dev/null || { echo "RL FAIL write $i"; return 1; }
    s=$(md5sum < /tmp/rl.w)
    echo "${s%% *}" > /tmp/rl.s$BLK.$i
    s=$(dd if=/tmp/rl.w bs=4096 count=1 2>/dev/null | md5sum)
    echo "${s%% *}" > /tmp/rl.s4096.$i
    i=$((i + 1))
done

rl_reader() {   # <r>: "reads errors bad" in /tmp/rl.res.<r>
    r=$1
    n=0 e=0 b=0
    i=$(( r * OBJS / READERS ))
    end=$(( $(cut -d. -f1 /proc/uptime) + SECS ))
    while [ "$(cut -d. -f1 /proc/uptime)" -lt $end ]; do
        o=$(( i * 4194304 + 8192 ))
        for len in "$BLK" 4096; do
            n=$((n + 1))
            if ! dd if="$dev" of=/tmp/rl.r.$r bs="$len" count=1 skip="$o" \
                    iflag=direct,skip_bytes 2>/dev/null; then
                e=$((e + 1))
                [ $e -le 3 ] && echo "RL read error reader $r object $i len $len uptime=$(cut -d' ' -f1 /proc/uptime)"
                continue
            fi
            got=$(md5sum < /tmp/rl.r.$r)
            got=${got%% *}
            read -r want < /tmp/rl.s$len.$i
            if [ "$got" != "$want" ]; then
                b=$((b + 1))
                [ $b -le 3 ] && echo "RL bad data reader $r object $i len $len got $got want $want"
            fi
        done
        i=$(( (i + 1) % OBJS ))
        sleep "$PAUSE"
    done
    echo "$n $e $b" > /tmp/rl.res.$r
}

(
    while sleep 5; do
        sed -n '/^REQUESTS/,/^LINGER/p' /sys/kernel/debug/ceph/*/osdc 2>/dev/null |
            awk -F'\t' -v up="$(cut -d' ' -f1 /proc/uptime)" \
                'NF > 8 && $(NF-1) + 0 > 10000 { print "RL-STUCK uptime=" up " " $0 }' |
            head -4
    done
) &
rlmon=$!

kc_mark READY
r=0
rlpids=
while [ $r -lt "$READERS" ]; do
    rl_reader $r &
    rlpids="$rlpids $!"
    r=$((r + 1))
done
wait $rlpids
kill $rlmon 2>/dev/null

rlfail=0
tn=0 te=0 tb=0
r=0
while [ $r -lt "$READERS" ]; do
    if [ -f /tmp/rl.res.$r ] && read -r n e b < /tmp/rl.res.$r; then
        echo "RL-READER $r reads $n errors $e bad $b"
        tn=$((tn + n))
        te=$((te + e))
        tb=$((tb + b))
    else
        echo "RL-READER $r no result"
        rlfail=1
    fi
    r=$((r + 1))
done
to=$(dmesg | grep -c 'tid [0-9]* on osd[0-9]* timeout')
echo "RL-TOTAL reads $tn errors $te bad $tb timeouts $to epoch $(sed -n 's/^epoch \([0-9]*\).*/\1/p' /sys/kernel/debug/ceph/*/osdmap 2>/dev/null | head -1)"
kc_rbd_unmap "$KC_RBD_ID" > /dev/null
[ $tn -gt 0 ] && [ $te = 0 ] && [ $tb = 0 ] && [ "$to" = 0 ] || rlfail=1
[ $rlfail = 0 ] && echo "RL OK" || echo "RL FAIL"
[ $rlfail = 0 ]
