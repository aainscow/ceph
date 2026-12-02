# Pool migration, guest side.  Maps SPEC, fills OBJS objects (spread over
# the PGs) and prints MIG-READY, then runs CYCLES cycles: verify every
# object, read and check one 4 KiB chunk of each, rewrite every other one
# with new data, verify again.  The host starts the migration after
# MIG-READY.  Afterwards the guest waits up to WAIT_RESIZE seconds for the
# device size to change: the host resizes the image once the migration is
# done, and the kernel only sees that if the header object's watch followed
# the migration.
# With HOSTCTL set the guest waits for a line from the host after MIG-READY
# and runs cycles until the host sends another, so that the loop covers the
# migration however long it takes; without it, CYCLES cycles.
# Prints MIG-CYCLE <n> OK|FAIL, MIG-RESIZE OK|TIMEOUT, MIG OK|FAIL.
# Variables: SPEC pool/image, OPTS map options, OBJS, CYCLES, HOSTCTL,
# WAIT_RESIZE.
OBJS=${OBJS:-48}
BLK=${BLK:-65536}
CYCLES=${CYCLES:-8}
WAIT_RESIZE=${WAIT_RESIZE:-0}
mfail=0

kc_rbd_map "${SPEC%%/*}" "${SPEC#*/}" "$OPTS" || { echo "MIG FAIL map"; return 1; }
dev=$KC_RBD_DEV
size0=$(cat /sys/block/${dev#/dev/}/size)

mig_write() {   # mig_write <i>
    o=$(( $1 * 4194304 + 8192 ))
    dd if=/dev/urandom of=/tmp/m.$1 bs="$BLK" count=1 2>/dev/null
    dd if=/tmp/m.$1 of="$dev" bs="$BLK" count=1 seek="$o" oflag=direct,seek_bytes \
        2>/dev/null || { echo "MIG write $1 failed"; return 1; }
}
mig_verify1() {  # mig_verify1 <i>: the 4 KiB at offset 8 KiB, one EC chunk
    o=$(( $1 * 4194304 + 8192 ))
    a=$(dd if="$dev" bs=4096 count=1 skip="$o" iflag=direct,skip_bytes 2>/dev/null |
        md5sum | cut -d' ' -f1)
    b=$(dd if=/tmp/m.$1 bs=4096 count=1 2>/dev/null | md5sum | cut -d' ' -f1)
    [ "$a" = "$b" ] || { echo "MIG verify1 $1 got $a want $b"; return 1; }
}
mig_verify() {  # mig_verify <i>
    o=$(( $1 * 4194304 + 8192 ))
    a=$(dd if="$dev" bs="$BLK" count=1 skip="$o" iflag=direct,skip_bytes 2>/dev/null |
        md5sum | cut -d' ' -f1)
    b=$(md5sum < /tmp/m.$1 | cut -d' ' -f1)
    [ "$a" = "$b" ] || { echo "MIG verify $1 got $a want $b"; return 1; }
}

i=0
while [ $i -lt "$OBJS" ]; do mig_write $i || mfail=1; i=$((i + 1)); done
echo "MIG-READY uptime=$(cut -d' ' -f1 /proc/uptime)"

if [ -n "$HOSTCTL" ]; then
    kc_wait_host 1800 > /dev/null || { echo "MIG FAIL nothing from the host"; return 1; }
fi
c=1
while :; do
    cf=0
    i=0
    while [ $i -lt "$OBJS" ]; do mig_verify $i || cf=1; i=$((i + 1)); done
    i=0
    while [ $i -lt "$OBJS" ]; do mig_verify1 $i || cf=1; i=$((i + 1)); done
    i=$((c % 2))
    while [ $i -lt "$OBJS" ]; do mig_write $i || cf=1; i=$((i + 2)); done
    i=0
    while [ $i -lt "$OBJS" ]; do mig_verify $i || cf=1; i=$((i + 1)); done
    if [ $cf = 0 ]; then
        echo "MIG-CYCLE $c OK uptime=$(cut -d' ' -f1 /proc/uptime)"
    else
        echo "MIG-CYCLE $c FAIL uptime=$(cut -d' ' -f1 /proc/uptime)"
        mfail=1
    fi
    c=$((c + 1))
    if [ -n "$HOSTCTL" ]; then
        read -r -t 0.1 -u 9 _l && break
    else
        [ $c -le "$CYCLES" ] || break
    fi
done
echo "MIG-LOOP-DONE uptime=$(cut -d' ' -f1 /proc/uptime)"

if [ "$WAIT_RESIZE" -gt 0 ]; then
    t=0
    while [ $t -lt "$WAIT_RESIZE" ]; do
        [ "$(cat /sys/block/${dev#/dev/}/size)" != "$size0" ] && break
        sleep 2
        t=$((t + 2))
    done
    if [ "$(cat /sys/block/${dev#/dev/}/size)" != "$size0" ]; then
        echo "MIG-RESIZE OK $size0 -> $(cat /sys/block/${dev#/dev/}/size)"
    else
        echo "MIG-RESIZE TIMEOUT"
        mfail=1
    fi
    # the data is still there after the resize
    i=0
    while [ $i -lt "$OBJS" ]; do mig_verify $i || mfail=1; i=$((i + 1)); done
fi

cat /sys/kernel/debug/ceph/*/osdmap 2>/dev/null | grep -E "^pool_migration|migration (src|target)"
kc_rbd_unmap "$KC_RBD_ID" >/dev/null
[ $mfail = 0 ] && echo "MIG OK" || echo "MIG FAIL"
[ $mfail = 0 ]
