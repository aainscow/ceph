# Torn read check: a writer rewrites a 64 KiB region alternately with all-X
# and all-Y while the reader reads it back N times.  The region spans
# several chunks of the EC pool, so its reads are split over the shards; a
# read that holds both letters is torn.
# A read that fails or comes back short counts as bad.
# Variables: SPEC pool/image, OPTS map options, OFF byte offset (default
# 8192), N reads (default 300).
OFF=${OFF:-8192}
N=${N:-300}
kc_rbd_map "${SPEC%%/*}" "${SPEC#*/}" "$OPTS" || return 1
for c in X Y; do
    dd if=/dev/zero bs=65536 count=1 2>/dev/null | tr '\0' "$c" > /tmp/fill$c
done
dd if=/tmp/fillX of="$KC_RBD_DEV" bs=65536 count=1 seek="$OFF" oflag=direct,seek_bytes 2>/dev/null ||
    { echo "TORN FAIL first write"; return 1; }
# open a session to every OSD first: single-chunk reads
i=0
while [ $i -lt 16 ]; do
    dd if="$KC_RBD_DEV" of=/dev/null bs=4096 count=1 skip=$((OFF + i * 4096)) iflag=direct,skip_bytes 2>/dev/null
    i=$((i + 1))
done
( while [ ! -f /tmp/stop ]; do
      for c in X Y; do
          dd if=/tmp/fill$c of="$KC_RBD_DEV" bs=65536 count=1 seek="$OFF" oflag=direct,seek_bytes 2>/dev/null
          # time for the shards to hear of the write and serve reads again
          sleep 0.1
      done
  done ) &
wpid=$!
torn=0 bad=0 i=0
while [ $i -lt "$N" ]; do
    if ! dd if="$KC_RBD_DEV" of=/tmp/r bs=65536 count=1 skip="$OFF" iflag=direct,skip_bytes 2>/dev/null ||
       [ "$(stat -c %s /tmp/r)" != 65536 ]; then
        bad=$((bad + 1))
        i=$((i + 1))
        continue
    fi
    nx=$(tr -d 'X' < /tmp/r | wc -c)
    ny=$(tr -d 'Y' < /tmp/r | wc -c)
    if [ "$nx" != 0 ] && [ "$ny" != 0 ]; then
        if [ $((nx + ny)) = 65536 ]; then torn=$((torn + 1)); else bad=$((bad + 1)); fi
    fi
    i=$((i + 1))
done
touch /tmp/stop
wait $wpid
echo "TORN-READS $torn of $N (other bad $bad)"
kc_rbd_unmap "$KC_RBD_ID" >/dev/null
[ $torn = 0 ] && [ $bad = 0 ]
