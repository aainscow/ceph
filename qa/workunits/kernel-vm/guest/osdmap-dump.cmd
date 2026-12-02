# The client's decoded osdmap, guest side.  Maps every pool/image of SPECS
# (space separated) with OPTS, which gives one kernel client for all of
# them, prints KVT-MARK CLIENT <id> and KVT-MARK READY, then answers the
# host's lines:
#   dump <tag> <epoch>  write new data to NOBJ objects of each image and read
#                       it back, until the client's osdmap epoch is at least
#                       <epoch> (the OSDs share newer maps with a client that
#                       sends ops); then print the debugfs osdmap, tabs made
#                       spaces and each line prefixed "OSDMAP <tag> ", between
#                       KVT-MARK OSDMAP-BEGIN <tag> and
#                       KVT-MARK OSDMAP-END <tag> <md5> <lines>
#   end                 unmap everything and finish
# Exits 0 only if every data check passed.
NOBJ=${NOBJ:-8}
fail=0
round=0
devs=
ids=

od_io() {       # one round of writes and reads on every image
    round=$((round + 1))
    _rc=0
    _n=0
    for _d in $devs; do
        _o=0
        while [ $_o -lt "$NOBJ" ]; do
            _off=$((_o * 4194304 + 8192))
            _s=0
            while [ $_s -lt 128 ]; do
                printf '%-511s\n' "kvt dev $_n obj $_o round $round sector $_s"
                _s=$((_s + 1))
            done > /tmp/pat
            dd if=/tmp/pat of="$_d" bs=65536 count=1 seek=$_off \
                oflag=direct,seek_bytes 2>/dev/null &&
            dd if="$_d" of=/tmp/got bs=65536 count=1 skip=$_off \
                iflag=direct,skip_bytes 2>/dev/null &&
            cmp -s /tmp/pat /tmp/got ||
                { echo "OD FAIL $_d object $_o round $round"; _rc=1; }
            _o=$((_o + 1))
        done
        _n=$((_n + 1))
    done
    return $_rc
}

od_epoch() {
    head -1 "$dbg/osdmap" | cut -d' ' -f2
}

for spec in $SPECS; do
    kc_rbd_map "${spec%%/*}" "${spec#*/}" "$OPTS" || { echo "OD FAIL map $spec"; return 1; }
    devs="$devs $KC_RBD_DEV"
    ids="$ids $KC_RBD_ID"
done
dbg=$(ls -d /sys/kernel/debug/ceph/*/ | head -1)
dbg=${dbg%/}
[ "$(ls -d /sys/kernel/debug/ceph/*/ | wc -l)" = 1 ] ||
    echo "OD more than one client: $(ls /sys/kernel/debug/ceph)"
kc_mark "CLIENT ${dbg##*.client}"
kc_mark READY

while line=$(kc_wait_host 3600); do
    set -- $line
    [ "$1" = dump ] || break
    tag=$2 want=$3
    t=0
    while :; do
        od_io || fail=1
        [ "$(od_epoch)" -ge "$want" ] && break
        [ $t -lt 300 ] || { echo "OD FAIL osdmap epoch $(od_epoch) < $want"; fail=1; break; }
        sleep 1
        t=$((t + 1))
    done
    tr '\t' ' ' < "$dbg/osdmap" > /tmp/om
    sum=$(md5sum < /tmp/om | cut -d' ' -f1)
    kc_mark "OSDMAP-BEGIN $tag"
    sed "s/^/OSDMAP $tag /" /tmp/om
    kc_mark "OSDMAP-END $tag $sum $(wc -l < /tmp/om)"
done
for id in $ids; do
    kc_rbd_unmap "$id" > /dev/null
done
[ $fail = 0 ] || kc_dmesg | tail -100
[ $fail = 0 ] && echo "OD OK"
[ $fail = 0 ]
