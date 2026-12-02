# Split reads into each kind of buffer the kernel's readers give them, and
# the truncation their sub-reads carry; guest side of t_fs_read_buffers.sh.
# Needs /tmp/kvt-bufio, which the host's command file before this one
# writes: one pread() into a buffer at a chosen offset of an anonymous or
# hugetlb mapping filled with 0xa5, counting the bytes outside the buffer
# that changed.
#   SPEC    image on an optimized EC 2+1 pool with 4 KiB chunks
#   POOL    CephFS data pool, optimized EC 2+1 with 16 KiB chunks; the
#           files go into DIR on it
# Setup: 32 KiB of random data around the start of the image's object 1;
# file "holes" (256 KiB, 4 KiB holes inside chunks 1, 2 and 3) and file
# "trunc" (64 KiB written, cut to 40000 bytes and grown back to 64 KiB,
# so that its truncate_seq is 2).  Prints KVT-MARK FSB-INO <file> <hex>,
# KVT-MARK FSB-WRITTEN, waits for the host to flush the MDS journal, then
# writes filler to every PG of both pools.
# Reads, each compared with a model and judged by the dynamic debug lines
# (one split read over both shards that did not go on to the primary,
# else filler and again, TRIES times):
#   rbd-bio   13824 bytes from 1536 before object 1: object 1's split read
#             starts 1536 bytes into the first bio_vec of dd's buffer
#   rbd-huge  the same into a hugetlb buffer at 512 bytes into it, whose
#             bio_vecs can span pages; canaries around it
#   odd       CephFS O_DIRECT, holes 13000~49929, into a buffer 1001 bytes
#             into its page; canaries around it
#   buffered  CephFS buffered read of all of holes (netfs, a folio queue)
#   unaligned holes 13000~49929 buffered on a nopagecache mount (a page
#             vector whose data starts 712 bytes into its first page)
#   trunc     trunc 4096~49152 with O_DIRECT, split; then on a mount without
#             read_from_replica, read whole by the primary
# odd, buffered and unaligned on a plain and on a sparseread mount; on the
# latter the shards must send more extents than the reads have chunks, so
# that holes inside chunks went through the zeroing.
# Prints FSB <TAG> OK|FAIL lines and FSB OK at the end if all passed.
DIR=${DIR:-kvt-fsbuf}
TRIES=${TRIES:-3}
FILL=${FILL:-96}
CH=16384
OBJ=4194304
B0=100000000000000
D=/mnt/$DIR
DYN=/sys/kernel/debug/dynamic_debug/control
BUFIO=/tmp/kvt-bufio
FNS="submit_ec_split_read ec_split_finish osd_sparse_read ceph_direct_read_write __ceph_sync_read ceph_netfs_issue_read"
P_DIRECT='sync_direct_read on file'
P_NETFS=' pos=[0-9]* orig_len='
P_SYNC='orig [0-9]*~[0-9]* reading '
fail=0 fills=0
fb_fail() { echo "FSB FAIL $*"; fail=1; }
trap 'cd /; umount /mnt 2>/dev/null' EXIT

fb_dyn() {      # <+p|-p>
    for _fn in $FNS; do
        grep -Eq "[] ]$_fn " $DYN || { fb_fail "no dynamic debug in $_fn"; continue; }
        echo "func $_fn $1" > $DYN
    done
}

# fb_piece <id> <offset> <length> <file> [direct]: the data of file <id> at
# <offset> (16-byte records), into <file> there
fb_piece() {
    seq $((B0 + $1 * 10000000000 + $2 / 16)) $((B0 + $1 * 10000000000 + ($2 + $3) / 16 - 1)) > /tmp/blk
    dd if=/tmp/blk of="$4" bs="$3" count=1 seek="$2" oflag=${5:+direct,}seek_bytes \
        conv=notrunc 2>/dev/null
}

# filler: a write to every PG after the test's writes, so that the shards
# serve them.  Two full stripes to each of FILL new files; a full stripe
# to the start of 128 objects of the image.
fb_fs_settle() {
    mkdir -p "$D/fill" || return 1
    head -c $((4 * CH)) /dev/urandom > /tmp/fill
    _i=0
    while [ $_i -lt "$FILL" ]; do
        dd if=/tmp/fill of="$D/fill/kvt-fill-$fills-$_i" bs=$((4 * CH)) count=1 \
            oflag=direct 2>/dev/null || return 1
        _i=$((_i + 1))
    done
    fills=$((fills + 1))
}
fb_rbd_settle() {
    head -c 8192 /dev/urandom > /tmp/fill
    _i=0
    while [ $_i -lt 128 ]; do
        dd if=/tmp/fill of="$DEV" bs=8192 count=1 seek=$(((64 + fills % 3 * 128 + _i) * OBJ)) \
            oflag=direct,seek_bytes 2>/dev/null || return 1
        _i=$((_i + 1))
    done
    fills=$((fills + 1))
}

# fb_dm <chunk>: what the dynamic debug lines in /tmp/dm say.  SPLITS: the
# "<off>~<len> over <n> shards" of each split read; NSPLIT: how many;
# PRIMARY: those that went on to the primary; BAD: sub-reads that failed;
# EXT: extents the OSDs sent for sparse reads; CHUNKS: chunks the split
# reads cover.
fb_dm() {
    eval "$(awk -v ch="$1" '
        /submit_ec_split_read req / {
            s = $0; sub(/.*submit_ec_split_read req [^ ]+ /, "", s); split(s, a, /[~ ]/)
            splits = splits (n++ ? "," : "") a[1] "~" a[2] "/" a[4]
            chunks += int((a[1] + a[2] - 1) / ch) - int(a[1] / ch) + 1 }
        /ec_split_finish req [^ ]+ sub / {
            s = $0; sub(/.*ec_split_finish req [^ ]+ /, "", s); split(s, a, " ")
            if (a[6] < 0 || a[8] != "0/0") bad++ }
        /ec_split_finish req [^ ]+ to the primary/ { prim++ }
        / got [0-9]+ extents/ { s = $0; sub(/.* got /, "", s); ext += s + 0 }
        END { printf "SPLITS=\"%s\" NSPLIT=%d PRIMARY=%d BAD=%d EXT=%d CHUNKS=%d\n",
                     splits, n, prim, bad, ext, chunks }' /tmp/dm)"
}

# fb_check <tag> <chunk> <splits> <path> <settle> <command...>: run the read
# command (it leaves the data in /tmp/got) until its split reads do not go
# on to the primary, compare with /tmp/want, and judge the dynamic debug
# lines.  <splits>: the "<off>~<len>/<shards>" wanted, or "any" for one or
# more of any extent over 2 shards.  <path>: a line of the CephFS read path
# wanted (PRETTYDEBUG lines do not name the function).
fb_check() {
    _tag=$1 _ch=$2 _want=$3 _path=$4 _settle=$5
    shift 5
    _try=1
    while :; do
        dmesg -C
        if ! "$@" > /tmp/cmd.out 2>&1; then
            fb_fail "$_tag read: $(tail -1 /tmp/cmd.out)"
            return
        fi
        dmesg > /tmp/dm
        if ! cmp -s /tmp/got /tmp/want; then
            fb_fail "$_tag data ($(stat -c %s /tmp/got) bytes, want $(stat -c %s /tmp/want)): $(cmp /tmp/got /tmp/want 2>&1 | head -1)"
            return
        fi
        fb_dm "$_ch"
        [ "$PRIMARY" = 0 ] && break
        [ $_try -lt "$TRIES" ] || { fb_fail "$_tag went on to the primary in all $TRIES tries"; return; }
        echo "FSB $_tag went on to the primary (try $_try): writing filler"
        $_settle || { fb_fail "$_tag filler"; return; }
        _try=$((_try + 1))
    done
    case $_want in
        any) echo ",$SPLITS," | grep -q '/2,' ||
                 { fb_fail "$_tag no split read over 2 shards: '$SPLITS'"; return; } ;;
        *) [ "$SPLITS" = "$_want" ] ||
               { fb_fail "$_tag split reads '$SPLITS', want '$_want'"; return; } ;;
    esac
    [ "$BAD" = 0 ] || { fb_fail "$_tag $BAD sub-reads failed"; return; }
    if [ -n "$_path" ] && ! grep -q -- "$_path" /tmp/dm; then
        fb_fail "$_tag did not go through $_path"
        return
    fi
    if [ "$SPARSE" = 1 ] && [ "$EXT" -le "$CHUNKS" ]; then
        fb_fail "$_tag the shards sent $EXT extents for $CHUNKS chunks: no hole inside a chunk"
        return
    fi
    echo "FSB $_tag OK split $SPLITS extents $EXT tries $_try $(grep '^BUFIO' /tmp/cmd.out)"
}

fb_drop() { sync; echo 3 > /proc/sys/vm/drop_caches; }

# the read commands: data into /tmp/got
rd_dd() {       # <file> <offset> <length> [direct]
    dd if="$1" of=/tmp/got bs="$3" count=1 skip="$2" iflag=${4:+direct,}skip_bytes
}
rd_whole() {    # <file>
    fb_drop
    dd if="$1" of=/tmp/got bs=65536
}
rd_buf() {      # <file> <offset> <length> <buffer offset> <plain|huge>
    $BUFIO "$1" "$2" "$3" "$4" "$5" direct /tmp/got
}
want() {        # <model> <offset> <length>
    dd if="$1" of=/tmp/want bs="$3" count=1 skip="$2" iflag=skip_bytes 2>/dev/null
}

fb_mount() {
    cd /
    umount /mnt 2>/dev/null
    kc_mount "nopoolperm${1:+,$1}" > /dev/null || { fb_fail "mount $1"; return 1; }
    SPARSE=0
    case ,$1, in *,sparseread,*) SPARSE=1 ;; esac
}

# fb_fs_reads <tag>: odd, buffered and unaligned reads of holes
fb_fs_reads() {
    want /tmp/m.holes 13000 49929
    fb_check "$1-odd" $CH "13000~49929/2" "$P_DIRECT" fb_fs_settle \
        rd_buf "$D/kvt-holes" 13000 49929 1001 plain
    cp /tmp/m.holes /tmp/want
    fb_check "$1-buffered" $CH any "$P_NETFS" fb_fs_settle \
        rd_whole "$D/kvt-holes"
    fb_mount "$2,nopagecache" || return
    want /tmp/m.holes 13000 49929
    fb_check "$1-unaligned" $CH "13000~49929/2" "$P_SYNC" fb_fs_settle \
        rd_dd "$D/kvt-holes" 13000 49929
}

[ -x $BUFIO ] || { echo "FSB FAIL no $BUFIO from the host"; return 1; }
command -v setfattr > /dev/null || { echo "FSB FAIL no setfattr (attr) on the node"; return 1; }
echo 4 > /proc/sys/vm/nr_hugepages
kc_rbd_map "${SPEC%%/*}" "${SPEC#*/}" read_from_replica=balance > /dev/null ||
    { echo "FSB FAIL map $SPEC"; return 1; }
DEV=$KC_RBD_DEV

# models: holes has data but in 20480-24576, 36864-40960, 53248-57344;
# trunc has data below 40000
truncate -s 262144 /tmp/m.holes
for p in "0 20480" "24576 12288" "40960 12288" "57344 204800"; do
    fb_piece 1 $p /tmp/m.holes
done
truncate -s 65536 /tmp/m.trunc
fb_piece 2 0 65536 /tmp/m.trunc
truncate -s 40000 /tmp/m.trunc
truncate -s 65536 /tmp/m.trunc

dd if=/dev/urandom of=/tmp/rbd.w bs=32768 count=1 2>/dev/null
dd if=/tmp/rbd.w of="$DEV" bs=32768 count=1 seek=$((OBJ - 16384)) oflag=direct,seek_bytes 2>/dev/null ||
    fb_fail "write the image"
fb_mount || return 1
rm -rf "$D"
mkdir "$D" && setfattr -n ceph.dir.layout.pool -v "$POOL" "$D" ||
    { echo "FSB FAIL layout pool $POOL"; return 1; }
for p in "0 20480" "24576 12288" "40960 12288" "57344 204800"; do
    fb_piece 1 $p "$D/kvt-holes" direct || fb_fail "write holes $p"
done
fb_piece 2 0 65536 "$D/kvt-trunc" direct || fb_fail "write trunc"
truncate -s 40000 "$D/kvt-trunc" && truncate -s 65536 "$D/kvt-trunc" || fb_fail "truncate trunc"
for f in holes trunc; do
    kc_mark "FSB-INO $f $(printf %x "$(stat -c %i "$D/kvt-$f")")"
done
sync
kc_mark FSB-WRITTEN
kc_wait_host 1200 > /dev/null || { echo "FSB FAIL nothing from the host"; return 1; }
fb_fs_settle || fb_fail "filler"
fb_rbd_settle || fb_fail "filler"
[ $fail = 0 ] || return 1

dmesg -C
fb_dyn +p
SPARSE=0
dd if=/tmp/rbd.w of=/tmp/want bs=13824 count=1 skip=$((16384 - 1536)) iflag=skip_bytes 2>/dev/null
fb_check rbd-bio 4096 "0~12288/2" "" fb_rbd_settle \
    rd_dd "$DEV" $((OBJ - 1536)) 13824 direct
if grep -q '^HugePages_Free: *[1-9]' /proc/meminfo; then
    fb_check rbd-huge 4096 "0~12288/2" "" fb_rbd_settle \
        rd_buf "$DEV" $((OBJ - 1536)) 13824 512 huge
else
    fb_fail "rbd-huge no hugetlb page: $(grep HugePages_ /proc/meminfo | tr '\n' ' ')"
fi

fb_mount read_from_replica=balance && {
    want /tmp/m.trunc 4096 49152
    fb_check trunc-split $CH "4096~49152/2" "$P_DIRECT" fb_fs_settle \
        rd_dd "$D/kvt-trunc" 4096 49152 direct
    fb_fs_reads plain read_from_replica=balance
}
fb_mount read_from_replica=balance,sparseread &&
    fb_fs_reads sparse read_from_replica=balance,sparseread
fb_mount && {
    want /tmp/m.trunc 4096 49152
    fb_check trunc-whole $CH "" "$P_DIRECT" true \
        rd_dd "$D/kvt-trunc" 4096 49152 direct
}
fb_dyn -p

rm -rf "$D" || fb_fail "rm $D"
cd /
umount /mnt || fb_fail "umount"
kc_rbd_unmap "$KC_RBD_ID" > /dev/null
[ $fail = 0 ] && echo "FSB OK"
[ $fail = 0 ]
