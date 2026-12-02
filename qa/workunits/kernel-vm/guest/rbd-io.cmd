# RBD data check: map SPEC, write MB MiB of random data with O_DIRECT, read
# it all back, then read a set of sub-ranges (inside one EC chunk, across
# chunks, across stripes and objects) and compare each with what was written.
# Variables (from the host's kvt_vm_start):
#   SPEC   pool/image
#   OPTS   map options, e.g. ms_mode=crc,read_from_replica=balance
#   MB     MiB to write (default 16)
#   KEEP   non-empty: leave the image mapped (for later commands)
#   PAUSE  non-empty: after the write, print KVT-MARK WRITTEN and wait for
#          a line from the host before reading
# Prints RBD-IO OK, or RBD-IO FAIL <reason> lines; exits 0 only if all passed.
MB=${MB:-16}
fail=0
rio_fail() { echo "RBD-IO FAIL $*"; fail=1; }

kc_rbd_map "${SPEC%%/*}" "${SPEC#*/}" "$OPTS" || { rio_fail "map rc=$?"; return 1; }
[ -b "$KC_RBD_DEV" ] || { rio_fail "no device"; return 1; }

dd if=/dev/urandom of=/tmp/w bs=1M count="$MB" 2>/dev/null
dd if=/tmp/w of="$KC_RBD_DEV" bs=1M count="$MB" oflag=direct 2>/dev/null ||
    rio_fail "write"
if [ -n "$PAUSE" ]; then
    kc_mark WRITTEN
    kc_wait_host 900 > /dev/null || { rio_fail "nothing from the host"; return 1; }
fi
dd if="$KC_RBD_DEV" of=/tmp/r bs=1M count="$MB" iflag=direct 2>/dev/null ||
    rio_fail "read"
w=$(md5sum < /tmp/w | cut -d' ' -f1)
r=$(md5sum < /tmp/r | cut -d' ' -f1)
[ "$w" = "$r" ] || rio_fail "full read md5 wrote $w read $r"
rm -f /tmp/r

# offset:length pairs (bytes, 512-aligned for O_DIRECT)
ranges="0:512 512:512 4096:4096 3584:1024 6144:4096 16384:16384 2048:12288
        12288:8192 32768:65536 1048064:1024 4193792:1024 4194304:4096
        4190208:16384 524288:1048576 1536:3072 8192:24576"
for rg in $ranges; do
    off=${rg%%:*} len=${rg#*:}
    [ $((off + len)) -le $((MB * 1048576)) ] || continue
    dd if="$KC_RBD_DEV" of=/tmp/p bs="$len" count=1 skip="$off" \
        iflag=direct,skip_bytes 2>/dev/null || { rio_fail "read $rg"; continue; }
    a=$(md5sum < /tmp/p | cut -d' ' -f1)
    b=$(dd if=/tmp/w bs="$len" count=1 skip="$off" iflag=skip_bytes 2>/dev/null |
        md5sum | cut -d' ' -f1)
    [ "$a" = "$b" ] || rio_fail "range $rg md5 got $a want $b"
done
rm -f /tmp/p

if [ $fail = 0 ]; then
    echo "RBD-IO OK $SPEC $MB MiB md5 $w"
fi
if [ -z "$KEEP" ]; then
    kc_rbd_unmap "$KC_RBD_ID" >/dev/null
    rm -f /tmp/w
fi
[ $fail = 0 ]
