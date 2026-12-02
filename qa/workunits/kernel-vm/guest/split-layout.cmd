# Split reads of chosen layouts, guest side (t_split_read_layout.sh).
# Maps SPEC_A (optimized EC 4+2, 4 KiB chunks) and SPEC_B (2+1, 4 KiB
# chunks) with OPTS and writes:
#   A  64 KiB of random data at the start of object 1, so every chunk
#      differs.
#   B  for each size S of SIZES an object of its own (1, 3, 5, ...): 0xa5
#      over its first 512 bytes and over the last 11776 bytes of the object
#      before it, then random data from 512 to S.
# Prints KVT-MARK SRL-CLIENT <A|B> <gid> and KVT-MARK SRL-WRITTEN and waits
# for the host, which writes filler to both pools.  Then, with dynamic debug
# on in submit_ec_split_read, ec_split_finish and __complete_request:
#   A  O_DIRECT reads of object 1 at 4608~8192, 12800~8192 and 8192~20480.
#      Each must match what was written and be one split read whose
#      sub-reads went to the shards wanted, in that order, with those byte
#      counts, and that completed with the read's length.
#   B  for each object, 512~12288 read with O_DIRECT right after the 12288
#      bytes before it, into the same buffer (dd bs=12288 count=2), so that
#      the buffer holds 0xa5 where the read leaves it alone.  The data must
#      be the object's from 512 up to S and zeros after (krbd zero-fills a
#      short read), and the split read must have got S - 512 bytes (0 if S
#      is 512): each shard its bytes below S.
# A read that went on to the primary (a shard had not heard that the write
# committed) is read again after more filler, up to TRIES times.
# Prints SRL <A|B> <object> <off>~<len> OK|FAIL lines with the tries and the
# reads that went to the primary, and SRL OK at the end if all passed.
OBJ=4194304
TRIES=${TRIES:-3}
SIZES=${SIZES:-5120 8192 8704 4096 512}
DYN=/sys/kernel/debug/dynamic_debug/control
fail=0
sl_fail() { echo "SRL FAIL $*"; fail=1; }

sl_dyn() {      # <+p|-p>
    for _fn in submit_ec_split_read ec_split_finish __complete_request; do
        grep -Eq "[] ]$_fn " $DYN || { sl_fail "no dynamic debug in $_fn"; continue; }
        echo "func $_fn $1" > $DYN
    done
}

# sl_settle <device> <stripe bytes> <first object>: a full stripe at the
# start of 128 objects, so that every PG has a write after the test's
sl_settle() {
    head -c "$2" /dev/urandom > /tmp/fill
    _i=0
    while [ $_i -lt 128 ]; do
        dd if=/tmp/fill of="$1" bs="$2" count=1 seek=$((($3 + _i) * OBJ)) \
            oflag=direct,seek_bytes 2>/dev/null || return 1
        _i=$((_i + 1))
    done
}
sl_fills=0

# sl_split <off>~<len>: what the dynamic debug lines in /tmp/dm say of the
# split read of that extent of an object.  SHARDS: its "over <n> shards";
# SUBS: "<shard>:<bytes>" of each sub-read in order; BAD: sub-reads that
# failed; PRIMARY: whether it went on to the primary; RESULT: what it
# completed with.
sl_split() {
    eval "$(awk -v rng="$1" '
        !req && index($0, "submit_ec_split_read req ") && index($0, " " rng " over ") {
            s = $0; sub(/.*submit_ec_split_read req /, "", s); split(s, a, " ")
            req = a[1]; shards = a[4]; next }
        !req || done { next }
        index($0, "ec_split_finish req " req " sub ") {
            s = $0; sub(/.*ec_split_finish req [^ ]+ /, "", s); split(s, a, " ")
            subs = subs (subs == "" ? "" : " ") a[4] ":" a[10]
            if (a[6] < 0 || a[8] != "0/0") bad++
            next }
        index($0, "ec_split_finish req " req " to the primary") { prim++; next }
        !done && index($0, "__complete_request req " req " ") {
            s = $0; sub(/.* result /, "", s); result = s + 0; done = 1 }
        END { printf "SHARDS=\"%s\" SUBS=\"%s\" BAD=%d PRIMARY=%d RESULT=\"%s\"\n",
                     shards, subs, bad, prim, done ? result : "none" }' /tmp/dm)"
}

# sl_bytes <k> <raw shard> <from> <to>: the bytes of [from, to) of an
# object in that data shard's 4 KiB chunks
sl_bytes() {
    _b=0 _c=$(($3 / 4096))
    while [ $((_c * 4096)) -lt "$4" ]; do
        if [ $((_c % $1)) = "$2" ]; then
            _s=$((_c * 4096))
            [ $_s -lt "$3" ] && _s=$3
            _e=$(((_c + 1) * 4096))
            [ $_e -gt "$4" ] && _e=$4
            [ $_e -gt $_s ] && _b=$((_b + _e - _s))
        fi
        _c=$((_c + 1))
    done
    echo $_b
}

# sl_read <label> <device> <stripe> <object> <off> <len> <subs> <result>:
# read the extent (and, for B, the 12288 bytes before it into the same
# buffer) until it completes as a split read, then judge it
sl_read() {
    _r="$1 $4 $5~$6"
    _try=1 _prim=0
    while :; do
        dmesg -C
        if [ "$1" = A ]; then
            dd if="$2" of=/tmp/got bs="$6" count=1 skip=$(($4 * OBJ + $5)) \
                iflag=direct,skip_bytes 2>/tmp/dd.err
        else
            dd if="$2" of=/tmp/pr bs="$6" count=2 skip=$(($4 * OBJ + $5 - $6)) \
                iflag=direct,skip_bytes 2>/tmp/dd.err
        fi || { sl_fail "$_r read: $(tail -1 /tmp/dd.err)"; return; }
        dmesg > /tmp/dm
        if [ "$1" = B ]; then
            [ "$(head -c "$6" /tmp/pr | tr -d '\245' | wc -c)" = 0 ] ||
                { sl_fail "$_r the $6 bytes before it are not all 0xa5"; return; }
            tail -c +$(($6 + 1)) /tmp/pr > /tmp/got
        fi
        cmp -s /tmp/got /tmp/want ||
            { sl_fail "$_r data ($(stat -c %s /tmp/got) bytes): $(cmp /tmp/got /tmp/want 2>&1 | head -1)"; return; }
        sl_split "$5~$6"
        [ -n "$SHARDS" ] || { sl_fail "$_r was not a split read"; return; }
        [ "$PRIMARY" = 0 ] && break
        _prim=$((_prim + 1))
        [ $_try -lt "$TRIES" ] || { sl_fail "$_r went on to the primary in all $TRIES tries"; break; }
        echo "SRL $_r went on to the primary (try $_try): writing filler"
        sl_settle "$2" "$3" $((100 + sl_fills % 3 * 128)) || sl_fail "filler"
        sl_fills=$((sl_fills + 1))
        _try=$((_try + 1))
    done
    kc_mark "SRL-PRIMARY $1 $4 $5~$6 $_prim"
    [ "$PRIMARY" = 0 ] || return
    if [ "$SUBS" != "$7" ] || [ "$BAD" != 0 ] || [ "$RESULT" != "$8" ]; then
        sl_fail "$_r sub-reads (shard:bytes) '$SUBS' with $BAD failed, result $RESULT; want '$7', result $8"
        return
    fi
    echo "SRL $_r OK over $SHARDS shards, sub-reads $SUBS, result $RESULT, tries $_try"
}

kc_rbd_map "${SPEC_A%%/*}" "${SPEC_A#*/}" "$OPTS" || { echo "SRL FAIL map $SPEC_A"; return 1; }
DA=$KC_RBD_DEV IA=$KC_RBD_ID
kc_rbd_map "${SPEC_B%%/*}" "${SPEC_B#*/}" "$OPTS" || { echo "SRL FAIL map $SPEC_B"; return 1; }
DB=$KC_RBD_DEV IB=$KC_RBD_ID
for i in "A $IA" "B $IB"; do
    kc_mark "SRL-CLIENT ${i% *} $(sed 's/^client//' /sys/bus/rbd/devices/${i#* }/client_id)"
done

dd if=/dev/urandom of=/tmp/a.w bs=65536 count=1 2>/dev/null
dd if=/tmp/a.w of="$DA" bs=65536 count=1 seek=$OBJ oflag=direct,seek_bytes 2>/dev/null ||
    sl_fail "write A"
head -c 12288 /dev/zero | tr '\0' '\245' > /tmp/a5
n=1
for s in $SIZES; do
    dd if=/tmp/a5 of="$DB" bs=12288 count=1 seek=$((n * OBJ - 11776)) \
        oflag=direct,seek_bytes 2>/dev/null || sl_fail "write B 0xa5 at object $n"
    head -c 512 /tmp/a5 > /tmp/b.m.$n
    if [ "$s" -gt 512 ]; then
        dd if=/dev/urandom of=/tmp/b.w bs=$((s - 512)) count=1 2>/dev/null
        dd if=/tmp/b.w of="$DB" bs=$((s - 512)) count=1 seek=$((n * OBJ + 512)) \
            oflag=direct,seek_bytes 2>/dev/null || sl_fail "write B object $n"
        cat /tmp/b.w >> /tmp/b.m.$n
    fi
    truncate -s 12800 /tmp/b.m.$n
    n=$((n + 2))
done
kc_mark SRL-WRITTEN
kc_wait_host 1200 > /dev/null || { sl_fail "nothing from the host"; return 1; }

sl_dyn +p
# split_read_shard_order_test with 512 for its 100: the reads start on
# shards 1, 3 and 2; the second wraps into the next stripe, the third has
# two chunks on shard 2
for c in "4608 8192 1:3584 2:4096 3:512" "12800 8192 3:3584 0:4096 1:512" \
         "8192 20480 2:8192 3:4096 0:4096 1:4096"; do
    set -- $c
    off=$1 len=$2
    shift 2
    dd if=/tmp/a.w of=/tmp/want bs="$len" count=1 skip="$off" iflag=skip_bytes 2>/dev/null
    sl_read A "$DA" 16384 1 "$off" "$len" "$*" "$len"
done
# split_read_short_object_test: the object ends inside chunk 1, at its end,
# inside chunk 2, at the start of chunk 1, and before the read
n=1
for s in $SIZES; do
    tail -c +513 /tmp/b.m.$n > /tmp/want
    end=$s
    [ "$end" -gt 12800 ] && end=12800
    res=$((end - 512))
    [ $res -lt 0 ] && res=0
    sl_read B "$DB" 8192 "$n" 512 12288 \
        "0:$(sl_bytes 2 0 512 $((res + 512))) 1:$(sl_bytes 2 1 512 $((res + 512)))" "$res"
    n=$((n + 2))
done
sl_dyn -p

kc_rbd_unmap "$IB" > /dev/null
kc_rbd_unmap "$IA" > /dev/null
[ $fail = 0 ] && echo "SRL OK"
[ $fail = 0 ]
