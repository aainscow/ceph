# CephFS split reads of sparse files, guest side.  The files of directory DIR
# (layout pool POOL: optimized EC 2+1, 16 KiB chunks) carry the layouts of
# the split_read_sparse_test KUnit case in their second object, a
# never-written second object (absent) and alternating 4 KiB of data and
# hole (many).  Every file has 0xa5 bytes over the last MiB of its first
# object.  The data is a function of the file and the offset, so every
# guest builds the same model in /tmp.
#   PHASE=write  make the files, print their inode numbers (KVT-MARK
#                FSSP-INO <file> <hex>) and KVT-MARK FSSP-WRITTEN, wait for
#                the host, then write filler so that the shards serve them
#   PHASE=read   read ranges back on a mount with MOPTS.  Each range is read
#                once alone: the data must match the model and the dynamic
#                debug lines must show a split read over both data shards
#                that completed without going to the primary (else filler
#                and again, TRIES times).  Then it is read right after a read
#                of the same length that leaves 0xa5 in the buffer, so that a
#                hole that is not zeroed shows.  SPARSE=1 also wants the
#                shards of the "many" reads to send more extents than a
#                sub-read's map starts with.
#   PHASE=clean  remove DIR
# Prints FSSP <TAG> <file> <offset>+<length> OK, FSSP <TAG> FAIL <reason>
# lines, and FSSP <TAG> OK at the end if all passed.
DIR=${DIR:-kvt-fssp}
TAG=${TAG:-$PHASE}
TRIES=${TRIES:-3}
FILL=${FILL:-96}
CH=16384
OBJ=4194304
O1=$OBJ
MB=1048576
B0=100000000000000
D=/mnt/$DIR
DYN=/sys/kernel/debug/dynamic_debug/control
FILES="full holes lead shard1none none eof objend absent many"
fail=0
fsp_fail() { echo "FSSP $TAG FAIL $*"; fail=1; }
trap 'cd /; umount /mnt 2>/dev/null' EXIT

fsp_id() {
    case $1 in
        full) echo 1 ;; holes) echo 2 ;; lead) echo 3 ;; shard1none) echo 4 ;;
        none) echo 5 ;; eof) echo 6 ;; objend) echo 7 ;; absent) echo 8 ;;
        many) echo 9 ;;
    esac
}

# fsp_layout <file>: "<p|d> <offset> <length>" per write, p for 0xa5 and d
# for data.  Chunk c of an object is on data shard c % 2.  The reads of the
# first seven files start 4 KiB into chunk 0 of object 1 and end 4 KiB into
# its chunk 3: shard 0 has chunks 0 and 2 of them, shard 1 chunks 1 and 3.
fsp_layout() {
    case $1 in
        absent|many) echo "p $((O1 - MB)) $MB" ;;
        *) echo "p $((O1 - MB)) $((MB + 4096))" ;;
    esac
    case $1 in
        full)       # all data
                    echo "d $((O1 + 4096)) $((4 * CH - 4096))" ;;
        holes)      # a hole at the end of chunk 0 and at the start of chunk 2
                    echo "d $((O1 + 4096)) 4096"
                    echo "d $((O1 + CH)) $CH"
                    echo "d $((O1 + 2 * CH + 4096)) $((CH - 4096))"
                    echo "d $((O1 + 8 * CH)) 4096" ;;
        lead)       # nothing in chunk 0: the read starts in a hole
                    echo "d $((O1 + CH)) $((2 * CH))"
                    echo "d $((O1 + 8 * CH)) 4096" ;;
        shard1none) # shard 1 has nothing in the object
                    echo "d $((O1 + 4096)) $((CH - 4096))"
                    echo "d $((O1 + 2 * CH)) $CH"
                    echo "d $((O1 + 8 * CH)) 4096" ;;
        none)       # no shard has anything in the range
                    echo "d $((O1 + 8 * CH)) 4096" ;;
        eof)        # the object and the file end 4 KiB into chunk 1
                    echo "d $((O1 + 4096)) $CH" ;;
        objend)     # the object ends there, the file goes on
                    echo "d $((O1 + 4096)) $CH"
                    echo "d $((2 * OBJ)) 4096" ;;
        absent)     # object 1 is never written
                    echo "d $((2 * OBJ)) 4096" ;;
        many)       # 2 extents in every chunk of the first MiB of object 1
                    i=0
                    while [ $i -lt 128 ]; do
                        echo "d $((O1 + i * 8192)) 4096"
                        i=$((i + 1))
                    done
                    echo "d $((O1 + 2 * MB)) 4096" ;;
    esac
}

# fsp_reads: "<file> <offset> <length> [extents a shard must send]".  Every
# read lies in one object, so it is one request, split over both shards.
fsp_reads() {
    for n in full holes lead shard1none none eof objend; do
        echo "$n $((O1 + 4096)) $((3 * CH))"
    done
    echo "absent $O1 $((3 * CH))"
    echo "absent $O1 $((16 * CH))"
    # 9 chunks a shard: 18 extents where a sub-read's map has room for 16,
    # and 36 for the reader's map of 16
    echo "many $O1 $((18 * CH)) 17"
    # 32 chunks a shard: 64 extents where the map has room for 34
    echo "many $O1 $((64 * CH)) 35"
}

# fsp_build <file> <path> [direct]: write the file's layout to <path>
fsp_build() {
    _id=$(fsp_id "$1")
    fsp_layout "$1" | while read -r kind off len; do
        if [ "$kind" = p ]; then
            head -c "$len" /dev/zero | tr '\0' '\245'
        else
            seq $((B0 + _id * 10000000000 + off / 16)) \
                $((B0 + _id * 10000000000 + (off + len) / 16 - 1))
        fi > /tmp/blk
        [ "$(stat -c %s /tmp/blk)" = "$len" ] ||
            { echo "FSSP $TAG FAIL $1: made $(stat -c %s /tmp/blk) bytes for $off+$len"; exit 1; }
        dd if=/tmp/blk of="$2" bs="$len" count=1 seek="$off" \
            oflag=${3:+direct,}seek_bytes conv=notrunc 2>/tmp/dd.err ||
            { echo "FSSP $TAG FAIL $1: write $off+$len: $(tail -1 /tmp/dd.err)"; exit 1; }
    done
}

# fsp_settle <name>: full-stripe writes to FILL new files.  A shard that is
# not the primary serves a read of an object only once a later write to the
# object's PG has told it that the object's last write committed.
fsp_settle() {
    mkdir -p "$D/fill" || return 1
    head -c $((4 * CH)) /dev/urandom > /tmp/fill
    _i=0
    while [ $_i -lt "$FILL" ]; do
        dd if=/tmp/fill of="$D/fill/kvt-fill-$1-$_i" bs=$((4 * CH)) count=1 \
            oflag=direct 2>/dev/null || return 1
        _i=$((_i + 1))
    done
}

# fsp_split: what the dynamic debug lines in /tmp/dm say of the one read
# they cover.  SHARDS: the n of each "over <n> shards"; SUBS: sub-reads that
# finished; BAD: those that did not succeed; NOENT: those that said -ENOENT;
# PRIMARY: reads sent on to the primary; EXT: the most extents one OSD sent.
fsp_split() {
    SHARDS=$(sed -n 's/.* over \([0-9]*\) shards.*/\1/p' /tmp/dm | tr '\n' ' ')
    grep 'ec_split_finish req [^ ]* sub [0-9]* shard' /tmp/dm > /tmp/subs
    SUBS=$(wc -l < /tmp/subs)
    BAD=$(grep -vc 'result [0-9][0-9]* rval 0/0 ' /tmp/subs)
    NOENT=$(grep -c 'result -2 ' /tmp/subs)
    PRIMARY=$(grep -c 'ec_split_finish req [^ ]* to the primary' /tmp/dm)
    EXT=$(sed -n 's/.* got \([0-9]*\) extents.*/\1/p' /tmp/dm | sort -n | tail -1)
    EXT=${EXT:-0}
}

# fsp_check <file> <offset> <length> [min extents]
fsp_check() {
    f=$D/kvt-$1
    r="$1 $2+$3"
    dd if="/tmp/m.$1" of=/tmp/want bs="$3" count=1 skip="$2" iflag=skip_bytes 2>/dev/null
    try=1
    while :; do
        dmesg -C
        if ! dd if="$f" of=/tmp/got bs="$3" count=1 skip="$2" \
                iflag=direct,skip_bytes 2>/tmp/dd.err; then
            fsp_fail "$r read: $(tail -1 /tmp/dd.err)"
            return
        fi
        dmesg > /tmp/dm
        if ! cmp -s /tmp/got /tmp/want; then
            fsp_fail "$r data ($(stat -c %s /tmp/got) bytes, want $(stat -c %s /tmp/want)): $(cmp /tmp/got /tmp/want 2>&1 | head -1)"
            return
        fi
        fsp_split
        [ "$SHARDS" = "2 " ] || { fsp_fail "$r not a split read over 2 shards: '$SHARDS'"; return; }
        [ "$PRIMARY" = 0 ] && break
        [ $try -lt "$TRIES" ] ||
            { fsp_fail "$r went on to the primary in all $TRIES tries"; return; }
        echo "FSSP $TAG $r went on to the primary (try $try): writing filler"
        fsp_settle "$TAG-$1-$2-$try" || { fsp_fail "filler"; return; }
        try=$((try + 1))
    done
    if [ "$1" = absent ]; then
        [ "$SUBS" = 2 ] && [ "$NOENT" = 2 ] ||
            { fsp_fail "$r $SUBS sub-reads, $NOENT with -ENOENT: $(tr '\n' '|' < /tmp/subs)"; return; }
    else
        [ "$SUBS" = 2 ] && [ "$BAD" = 0 ] ||
            { fsp_fail "$r $SUBS sub-reads, $BAD failed: $(tr '\n' '|' < /tmp/subs)"; return; }
    fi
    if [ -n "$4" ] && [ "$SPARSE" = 1 ] && [ "$EXT" -lt "$4" ]; then
        fsp_fail "$r a shard sent at most $EXT extents, fewer than $4: the maps did not have to grow"
        return
    fi
    # The same range again, read into a buffer that holds 0xa5 from the read
    # of the range before it, which is all 0xa5.
    if ! dd if="$f" of=/tmp/pr bs="$3" count=2 skip=$(($2 - $3)) \
            iflag=direct,skip_bytes 2>/tmp/dd.err; then
        fsp_fail "$r read after 0xa5: $(tail -1 /tmp/dd.err)"
        return
    fi
    [ "$(head -c "$3" /tmp/pr | tr -d '\245' | wc -c)" = 0 ] ||
        { fsp_fail "$r the range before it is not all 0xa5"; return; }
    tail -c +$(($3 + 1)) /tmp/pr > /tmp/got
    if ! cmp -s /tmp/got /tmp/want; then
        fsp_fail "$r data after 0xa5 ($(stat -c %s /tmp/got) bytes): $(cmp /tmp/got /tmp/want 2>&1 | head -1)"
        return
    fi
    echo "FSSP $TAG $r OK sub-reads $SUBS extents $EXT tries $try"
}

kc_mount "$MOPTS" || { echo "FSSP $TAG FAIL mount"; return 1; }
case $PHASE in
write)
    command -v setfattr > /dev/null || { echo "FSSP $TAG FAIL no setfattr (attr) on the node"; return 1; }
    rm -rf "$D"
    mkdir "$D" && setfattr -n ceph.dir.layout.pool -v "$POOL" "$D" ||
        { echo "FSSP $TAG FAIL layout pool $POOL"; return 1; }
    for n in $FILES; do
        fsp_build "$n" "$D/kvt-$n" direct || { fail=1; continue; }
        kc_mark "FSSP-INO $n $(printf %x "$(stat -c %i "$D/kvt-$n")")"
    done
    sync
    kc_mark FSSP-WRITTEN
    kc_wait_host 1200 > /dev/null || fsp_fail "nothing from the host"
    fsp_settle "$TAG" || fsp_fail "filler"
    ;;
read)
    for n in $FILES; do
        [ -f "$D/kvt-$n" ] || fsp_fail "no file $D/kvt-$n"
        fsp_build "$n" "/tmp/m.$n" || fail=1
    done
    dmesg -C || fsp_fail "dmesg -C"
    for fn in submit_ec_split_read ec_split_finish osd_sparse_read; do
        grep -Eq "[] ]$fn " $DYN || fsp_fail "no dynamic debug in $fn"
        echo "func $fn +p" > $DYN
    done
    if [ $fail = 0 ]; then
        fsp_reads > /tmp/reads
        while read -r n off len ext; do
            fsp_check "$n" "$off" "$len" "$ext"
        done < /tmp/reads
    fi
    for fn in submit_ec_split_read ec_split_finish osd_sparse_read; do
        echo "func $fn -p" > $DYN
    done
    ;;
clean)
    rm -rf "$D" || fsp_fail "rm $D"
    ;;
esac
cd /
umount /mnt || fsp_fail "umount"
[ $fail = 0 ] && echo "FSSP $TAG OK"
[ $fail = 0 ]
