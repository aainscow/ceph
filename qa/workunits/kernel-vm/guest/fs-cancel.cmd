# A reader killed in the middle of a CephFS split read, guest side.  The file
# is DIR/kvt-cancel, FSZ bytes whose data is a function of the offset, on
# layout pool POOL (optimized EC, K data shards, 16 KiB chunks).  The read is
# K+1 chunks from 4 KiB in: one sub-read on each data shard.
#   PHASE=setup  write the file, print KVT-MARK FSCAN-INO <hex> and
#                FSCAN-WRITTEN, wait for the host, write filler so that the
#                shards serve the file
#   PHASE=round  mount with MOPTS and read the range until it completes as a
#                split read (FSCAN-WARM).  On "go <osd>...", the host holding
#                those OSDs, read it in the background with dd iflag=direct
#                until debugfs osdc shows NEXP requests: the read, and one
#                sub-read on each of those OSDs (FSCAN-OSDC lines, FSCAN-OUT).
#                On "kill", kill -9 the dd: it must be gone at once and osdc
#                must say REQUESTS 0 (FSCAN-KILLED).  On "released", wait up
#                to LATE s for the replies to the cancelled sub-reads, which
#                must be dropped as replies to unknown tids (FSCAN-LATE).  On
#                "verify", read the range and the file again, unmount, and
#                look for unreferenced libceph objects if kmemleak is on.
#   PHASE=clean  remove DIR
# Prints FSCAN <TAG> FAIL <reason> lines, and FSCAN <TAG> OK if all passed.
DIR=${DIR:-kvt-fscan}
TAG=${TAG:-$PHASE}
K=${K:-2}
FSZ=${FSZ:-262144}
LATE=${LATE:-300}
FILL=${FILL:-96}
CH=16384
OFF=4096
LEN=$(((K + 1) * CH))
B0=100000000000000
D=/mnt/$DIR
F=$D/kvt-cancel
DYN=/sys/kernel/debug/dynamic_debug/control
KML=/sys/kernel/debug/kmemleak
fail=0
fsc_fail() { echo "FSCAN $TAG FAIL $*"; fail=1; }
trap 'cd /; umount /mnt 2>/dev/null' EXIT

fsc_dyn() {     # fsc_dyn <+p|-p> <function>...
    _f=$1
    shift
    for _fn in "$@"; do
        grep -Eq "[] ]$_fn " $DYN || fsc_fail "no dynamic debug in $_fn"
        echo "func $_fn $_f" > $DYN
    done
}

# fsc_settle <name>: full-stripe writes to FILL new files.  A shard that is
# not the primary serves a read of an object only once a later write to the
# object's PG has told it that the object's last write committed.
fsc_settle() {
    mkdir -p "$D/fill" || return 1
    head -c $((2 * K * CH)) /dev/urandom > /tmp/fill
    _i=0
    while [ $_i -lt "$FILL" ]; do
        dd if=/tmp/fill of="$D/fill/kvt-fill-$1-$_i" bs=$((2 * K * CH)) count=1 \
            oflag=direct 2>/dev/null || return 1
        _i=$((_i + 1))
    done
}

# fsc_read: read the range and compare; SPLIT is then "done" for a split
# read over K shards that completed, "primary" for one that went on to the
# primary, and "no" for a read that was not split.  Fails on wrong data.
fsc_read() {
    SPLIT=no
    dmesg -C
    if ! dd if="$F" of=/tmp/got bs=$LEN count=1 skip=$OFF \
            iflag=direct,skip_bytes 2>/tmp/dd.err; then
        fsc_fail "read: $(tail -1 /tmp/dd.err)"
        return 1
    fi
    dmesg > /tmp/dm
    if ! cmp -s /tmp/got /tmp/want; then
        fsc_fail "data: $(cmp /tmp/got /tmp/want 2>&1 | head -1)"
        return 1
    fi
    if grep -q " over $K shards" /tmp/dm; then
        SPLIT=done
        grep -q 'ec_split_finish req [^ ]* to the primary' /tmp/dm && SPLIT=primary
    fi
    return 0
}

fsc_alive() {   # the process exists and is not a zombie
    [ -d "/proc/$1" ] && ! grep -q '^State:[[:space:]]*[ZX]' "/proc/$1/status" 2>/dev/null
}

# fsc_leaks: kmemleak records whose backtrace is in libceph or ceph, in full
# (they fail the run); other suspects are only counted.
fsc_leaks() {
    [ -w $KML ] || { echo "FSCAN $TAG kmemleak is not on"; return 0; }
    sleep 6
    echo scan > $KML
    sleep 6
    echo scan > $KML
    awk '
        function flush() { if (rec != "") { if (hit) { n++; printf "%s", rec } else other++ } }
        /^unreferenced object/ { flush(); rec = ""; hit = 0; bt = 0 }
        { rec = rec $0 "\n" }
        /^  backtrace/ { bt = 1; next }
        bt && /ceph|osd|ec_split|crush|messenger|msgr/ { hit = 1 }
        END { flush(); printf "FSCAN kmemleak: %d libceph/ceph, %d other suspects\n", n, other
              exit (n > 0) }' $KML || fsc_fail "kmemleak found unreferenced libceph or ceph objects"
}

seq $B0 $((B0 + FSZ / 16 - 1)) > /tmp/model
[ "$(stat -c %s /tmp/model)" = "$FSZ" ] || { echo "FSCAN $TAG FAIL model"; return 1; }
dd if=/tmp/model of=/tmp/want bs=$LEN count=1 skip=$OFF iflag=skip_bytes 2>/dev/null
# what kmemleak suspects before the file system is mounted is not ours
[ "$PHASE" = round ] && [ -w $KML ] && { echo scan > $KML; echo clear > $KML; }
kc_mount "$MOPTS" || { echo "FSCAN $TAG FAIL mount"; return 1; }

case $PHASE in
setup)
    command -v setfattr > /dev/null || { echo "FSCAN $TAG FAIL no setfattr (attr) on the node"; return 1; }
    rm -rf "$D"
    mkdir "$D" && setfattr -n ceph.dir.layout.pool -v "$POOL" "$D" ||
        { echo "FSCAN $TAG FAIL layout pool $POOL"; return 1; }
    dd if=/tmp/model of="$F" bs="$FSZ" count=1 oflag=direct 2>/dev/null || fsc_fail "write"
    sync
    kc_mark "FSCAN-INO $(printf %x "$(stat -c %i "$F")")"
    kc_mark FSCAN-WRITTEN
    kc_wait_host 1200 > /dev/null || fsc_fail "nothing from the host"
    fsc_settle setup || fsc_fail "filler"
    ;;
round)
    case ,$MOPTS, in
        *,sparseread,*) op=sparse-read,get-internal-versions-v2 ;;
        *) op=read,get-internal-versions-v2 ;;
    esac
    dmesg -C || fsc_fail "dmesg -C"
    fsc_dyn +p submit_ec_split_read ec_split_finish
    try=1
    while fsc_read; do
        [ $SPLIT = done ] && break
        [ $SPLIT = primary ] && [ $try -lt 3 ] ||
            { fsc_fail "the warm-up read did not complete as a split read ($SPLIT)"; break; }
        echo "FSCAN $TAG the warm-up read went on to the primary: writing filler"
        fsc_settle "$TAG-$try" || { fsc_fail "filler"; break; }
        try=$((try + 1))
    done
    [ $fail = 0 ] && echo "FSCAN $TAG warm-up read OK (tries $try)"
    kc_mark FSCAN-WARM

    go=$(kc_wait_host 900) || fsc_fail "no go from the host"
    held=${go#go }
    nheld=$(echo $held | wc -w)
    dmesg -C
    fsc_dyn +p get_reply
    dd if="$F" of=/tmp/held bs=$LEN count=1 skip=$OFF iflag=direct,skip_bytes 2>/dev/null &
    dpid=$!
    ok=0 req=- t=0
    while [ $t -lt 300 ]; do
        kc_osdc > /tmp/osdc
        req=$(sed -n 's/^REQUESTS \([0-9]*\) .*/\1/p' /tmp/osdc | head -1)
        awk 'NR == 1 { next } /^LINGER REQUESTS/ { exit } { print }' /tmp/osdc > /tmp/osdc.req
        n=0
        for o in $held; do
            c=$(awk -F'\t' -v o="osd$o" -v obj="$OBJ" -v op="$op" \
                '$2 == o && $8 == obj && $NF == op' /tmp/osdc.req | wc -l)
            [ "$c" = 1 ] && n=$((n + 1))
        done
        fsc_alive $dpid || break
        if [ "$req" = "$NEXP" ] && [ $n = "$nheld" ] &&
           [ "$(wc -l < /tmp/osdc.req)" = "$nheld" ]; then
            ok=1
            break
        fi
        sleep 0.2
        t=$((t + 1))
    done
    tr '\t' ' ' < /tmp/osdc.req | while read -r l; do kc_mark "FSCAN-OSDC $l"; done
    tids=$(awk -F'\t' '{ print $2 ":" $1 }' /tmp/osdc.req | tr '\n' ' ')
    kc_mark "FSCAN-OUT ok=$ok requests=$req tids=$tids"
    [ $ok = 1 ] || fsc_fail "osdc did not show REQUESTS $NEXP with one sub-read on each of osd $held"

    [ "$(kc_wait_host 600)" = kill ] || fsc_fail "no kill from the host"
    gone=0
    if fsc_alive $dpid; then
        kill -9 $dpid
        t=0
        while fsc_alive $dpid && [ $t -lt 100 ]; do
            sleep 0.1
            t=$((t + 1))
        done
        fsc_alive $dpid || gone=1
        [ $gone = 1 ] || fsc_fail "dd is still there 10 s after kill -9"
    else
        fsc_fail "the read had finished before the kill"
    fi
    fsc_alive $dpid || wait $dpid 2>/dev/null
    kc_osdc > /tmp/osdc
    req=$(sed -n 's/^REQUESTS \([0-9]*\) .*/\1/p' /tmp/osdc | head -1)
    lines=$(awk 'NR == 1 { next } /^LINGER REQUESTS/ { exit } { print }' /tmp/osdc | wc -l)
    kc_mark "FSCAN-KILLED requests=$req listed=$lines"
    [ "$req" = 0 ] && [ "$lines" = 0 ] ||
        fsc_fail "after the kill osdc has REQUESTS $req and $lines requests listed"

    [ "$(kc_wait_host 600)" = released ] || fsc_fail "no released from the host"
    want=$(echo $tids | wc -w)
    t=0
    while :; do
        dmesg > /tmp/dm
        seen=0
        for p in $tids; do
            grep -q "get_reply ${p%%:*} tid ${p#*:} unknown, skipping" /tmp/dm && seen=$((seen + 1))
        done
        [ $seen -ge "$want" ] || [ $t -ge "$LATE" ] && break
        sleep 2
        t=$((t + 2))
    done
    reset=$(grep -c 'not responding to keepalives' /tmp/dm)
    kc_mark "FSCAN-LATE seen=$seen of=$want reset=$reset after=${t}s"
    if [ $seen -lt "$want" ] && [ "$reset" = 0 ]; then
        fsc_fail "$seen of $want replies to the cancelled sub-reads came back in ${LATE}s"
    fi
    fsc_dyn -p get_reply

    [ "$(kc_wait_host 600)" = verify ] || fsc_fail "no verify from the host"
    fsc_read && echo "FSCAN $TAG read after the release OK ($SPLIT)"
    if ! dd if="$F" bs="$FSZ" count=1 iflag=direct 2>/dev/null | cmp -s - /tmp/model; then
        fsc_fail "the file does not match after the release"
    fi
    fsc_dyn -p submit_ec_split_read ec_split_finish
    ;;
clean)
    rm -rf "$D" || fsc_fail "rm $D"
    ;;
esac
cd /
umount /mnt || fsc_fail "umount"
[ "$PHASE" = round ] && fsc_leaks
[ $fail = 0 ] && echo "FSCAN $TAG OK"
[ $fail = 0 ]
