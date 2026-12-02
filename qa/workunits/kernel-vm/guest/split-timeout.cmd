# A split read whose sub-reads time out, guest side (t_split_read_timeout.sh).
# Maps SPEC (optimized EC 4+2, 4 KiB chunks; PREFIX the prefix of its data
# objects) with OPTS, which hold read_from_replica=balance and
# osd_request_timeout=T, prints KVT-MARK ST-CLIENT <gid>, writes 64 KiB of
# random data at the start of object OBJN
# and prints KVT-MARK ST-WRITTEN.  After the host's "go" (filler written) it
# reads 4608~7680 of the object (chunks 1-2) until that completes as a
# split read over 2 shards that did not go to the primary (filler and again,
# TRIES times), and prints KVT-MARK ST-WARM.  The host cuts this node off
# from some OSDs and sends "cut <osd>...".  The guest then reads 4096~8192
# (chunks 1-2: shards 1 and 2) with O_DIRECT, which must:
#   - fail with ETIMEDOUT, T to T + SLACK seconds after it started;
#   - be one split read over 2 shards that did not go on to the primary,
#     whose sub-reads on the cut OSDs ended with -ETIMEDOUT;
#   - leave "tid N on osdM timeout" in the kernel log for each cut OSD;
#   - leave nothing of it in debugfs osdc: no request for the object, and
#     no request counted that is not listed (a split read's own request is
#     counted while its sub-reads are out, but not listed).
# It prints KVT-MARK ST-READ with what it saw, waits for "mended", maps the
# image again without osd_request_timeout (a new client: the old sessions
# to the cut OSDs may wait on TCP retransmission for longer than T) and
# reads the range again: it must match.
# Prints ST OK|FAIL lines; exits 0 only if all passed.
OBJ=4194304
OBJN=${OBJN:-1}
T=${T:-20}
SLACK=${SLACK:-30}
TRIES=${TRIES:-3}
DYN=/sys/kernel/debug/dynamic_debug/control
base=$((OBJN * OBJ))
fail=0 fills=0
st_fail() { echo "ST FAIL $*"; fail=1; }
st_up() { cut -d' ' -f1 /proc/uptime; }

st_dyn() {      # <+p|-p>
    for _fn in submit_ec_split_read ec_split_finish; do
        grep -Eq "[] ]$_fn " $DYN || { st_fail "no dynamic debug in $_fn"; continue; }
        echo "func $_fn $1" > $DYN
    done
}

# a full stripe at the start of 128 objects: a write to every PG after the
# test's, so that the shards serve it
st_settle() {
    head -c 16384 /dev/urandom > /tmp/fill
    _i=0
    while [ $_i -lt 128 ]; do
        dd if=/tmp/fill of="$DEV" bs=16384 count=1 seek=$(((64 + fills % 3 * 128 + _i) * OBJ)) \
            oflag=direct,seek_bytes 2>/dev/null || return 1
        _i=$((_i + 1))
    done
    fills=$((fills + 1))
}

# st_read <off> <len>: O_DIRECT read of the object's range into /tmp/got,
# compared with what was written; the kernel log meanwhile in /tmp/dm
st_read() {
    dmesg -C
    dd if="$DEV" of=/tmp/got bs="$2" count=1 skip=$((base + $1)) \
        iflag=direct,skip_bytes 2>/tmp/dd.err
    _rc=$?
    dmesg > /tmp/dm
    [ $_rc = 0 ] || return $_rc
    dd if=/tmp/st.w bs="$2" count=1 skip="$1" iflag=skip_bytes 2>/dev/null | cmp -s - /tmp/got
}

kc_rbd_map "${SPEC%%/*}" "${SPEC#*/}" "$OPTS" || { echo "ST FAIL map"; return 1; }
DEV=$KC_RBD_DEV
kc_mark "ST-CLIENT $(sed 's/^client//' /sys/bus/rbd/devices/$KC_RBD_ID/client_id)"
oid=$(printf '%s.%016x' "$PREFIX" "$OBJN")
dd if=/dev/urandom of=/tmp/st.w bs=65536 count=1 2>/dev/null
dd if=/tmp/st.w of="$DEV" bs=65536 count=1 seek=$base oflag=direct,seek_bytes 2>/dev/null ||
    { echo "ST FAIL write"; return 1; }
kc_mark ST-WRITTEN
kc_wait_host 1200 > /dev/null || { echo "ST FAIL nothing from the host"; return 1; }

st_dyn +p
try=1
while :; do
    st_read 4608 7680 || { st_fail "warm-up read: $(tail -1 /tmp/dd.err)"; break; }
    if ! grep -q ' 4608~7680 over 2 shards' /tmp/dm; then
        st_fail "the warm-up read was not split over 2 shards"
        break
    fi
    grep -q 'ec_split_finish req [^ ]* to the primary' /tmp/dm || break
    [ $try -lt "$TRIES" ] || { st_fail "the warm-up read went to the primary in all $TRIES tries"; break; }
    echo "ST the warm-up read went to the primary (try $try): writing filler"
    st_settle || st_fail "filler"
    try=$((try + 1))
done
kc_mark ST-WARM
cut=$(kc_wait_host 900) || { echo "ST FAIL no cut from the host"; return 1; }
cut=${cut#cut }

t0=$(st_up)
st_read 4096 8192
rc=$?
t1=$(st_up)
secs=$(echo "$t0 $t1" | awk '{ printf "%d", $2 - $1 }')
err=$(tail -1 /tmp/dd.err)
kc_osdc > /tmp/osdc
reqs=$(sed -n 's/^REQUESTS \([0-9]*\) .*/\1/p' /tmp/osdc | head -1)
awk 'NR == 1 { next } /^LINGER REQUESTS/ { exit } { print }' /tmp/osdc > /tmp/osdc.req
listed=$(wc -l < /tmp/osdc.req)
mine=$(awk -F'\t' -v oid="$oid" '$8 == oid' /tmp/osdc.req | wc -l)
split=$(grep -c ' 4096~8192 over 2 shards' /tmp/dm)
prim=$(grep -c 'ec_split_finish req [^ ]* to the primary' /tmp/dm)
subs=$(sed -n 's/.*ec_split_finish req [^ ]* sub [0-9]* shard \([0-9]*\) result \(-*[0-9]*\) .*/\1:\2/p' /tmp/dm |
       tr '\n' ' ')
tos=$(sed -n 's/.*tid [0-9]* on osd\([0-9]*\) timeout.*/\1/p' /tmp/dm | sort -u | tr '\n' ' ')
kc_mark "ST-READ rc=$rc secs=$secs split=$split primary=$prim subs=$subs timeouts=$tos requests=$reqs listed=$listed object=$mine"
echo "ST read 4096~8192 with osd $cut cut: rc $rc after ${secs}s ($err)"
if [ $rc = 0 ]; then
    st_fail "the read succeeded: it went to the primary instead of timing out"
else
    case $err in
        *"timed out"*) ;;
        *) st_fail "the read failed with '$err', not a timeout" ;;
    esac
fi
[ "$secs" -ge $((T - 1)) ] && [ "$secs" -le $((T + SLACK)) ] ||
    st_fail "the read ended after ${secs}s, osd_request_timeout is ${T}s"
[ "$split" = 1 ] || st_fail "$split split reads of 4096~8192 over 2 shards"
[ "$prim" = 0 ] || st_fail "the split read went on to the primary"
for o in $cut; do
    case " $tos " in *" $o "*) ;; *) st_fail "no 'on osd$o timeout' in the kernel log" ;; esac
done
n=0
for s in $subs; do
    [ "${s#*:}" = -110 ] && n=$((n + 1))
done
[ $n = "$(echo $cut | wc -w)" ] || st_fail "sub-reads (shard:result) '$subs': $n timed out, $(echo $cut | wc -w) OSDs were cut"
[ "$reqs" = "$listed" ] && [ "$mine" = 0 ] ||
    st_fail "after the read osdc has REQUESTS $reqs, $listed requests listed, $mine of them for $oid"
st_dyn -p

[ "$(kc_wait_host 900)" = mended ] || st_fail "no mended from the host"
kc_rbd_unmap "$KC_RBD_ID" > /dev/null || st_fail "unmap"
kc_rbd_map "${SPEC%%/*}" "${SPEC#*/}" read_from_replica=balance > /dev/null || { echo "ST FAIL map again"; return 1; }
DEV=$KC_RBD_DEV
st_read 4096 8192 || st_fail "the read after the mend: $(tail -1 /tmp/dd.err)"
kc_rbd_unmap "$KC_RBD_ID" > /dev/null
[ $fail = 0 ] && echo "ST OK"
[ $fail = 0 ]
