# A shard that fails its reads, guest side.  Writes 64 KiB at the start of
# object OBJ of the image and reads it back, prints KVT-MARK WRITTEN and
# waits for the host, which makes one shard of that object return EIO.  Then
# the same range is read whole (a split read, one of whose sub-reads fails)
# and one chunk at a time (direct reads, one of which hits the bad shard).
# Every read must still return what was written.
# Variables: SPEC pool/image, OPTS map options, OBJ (default 1).
OBJ=${OBJ:-1}
off=$((OBJ * 4194304))
kc_rbd_map "${SPEC%%/*}" "${SPEC#*/}" "$OPTS" || return 1
dd if=/dev/urandom of=/tmp/pat bs=65536 count=1 2>/dev/null
dd if=/tmp/pat of="$KC_RBD_DEV" bs=65536 count=1 seek="$off" \
    oflag=direct,seek_bytes 2>/dev/null || { echo "EIO-TEST FAIL write"; return 1; }
eio_read() {    # eio_read <length> <offset in the range>
    dd if="$KC_RBD_DEV" of=/tmp/got bs="$1" count=1 skip=$((off + $2)) \
        iflag=direct,skip_bytes 2>/dev/null || return 1
    dd if=/tmp/pat bs="$1" count=1 skip="$2" iflag=skip_bytes 2>/dev/null |
        cmp -s - /tmp/got
}
eio_read 65536 0 || { echo "EIO-TEST FAIL read before the error"; return 1; }
kc_mark WRITTEN
kc_wait_host 600 > /dev/null || { echo "EIO-TEST FAIL nothing from the host"; return 1; }
fail=0
eio_read 65536 0 || { echo "EIO-TEST FAIL whole range"; fail=1; }
i=0
while [ $i -lt 16 ]; do
    eio_read 4096 $((i * 4096)) || { echo "EIO-TEST FAIL chunk $i"; fail=1; }
    i=$((i + 1))
done
kc_rbd_unmap "$KC_RBD_ID" > /dev/null
[ $fail = 0 ] && echo "EIO-TEST OK"
[ $fail = 0 ]
