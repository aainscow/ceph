# Sparse reads while readers are killed, guest side.  READERS readers read
# NFILES files of SIZE bytes (one object each) with O_DIRECT on a sparseread
# mount with MOPTS, so that their requests go to the same OSDs and their
# replies queue on the same connections; every KILL_INTERVAL seconds one
# reader's dd is killed, which cancels its request from its own task.  Every
# read that completes must match the file.  Runs for DURATION seconds.
#
# Prints FSKILL <TAG> reads <n> killed <n> errors <n> wrong <n> zeros <n>.
# Exit status: 0 every completed read was right, 3 wrong data, 4 reads
# failed, 2 the test could not run.
DURATION=${DURATION:-240}
READERS=${READERS:-8}
NFILES=${NFILES:-2}
SIZE=${SIZE:-4194304}
KILL_INTERVAL=${KILL_INTERVAL:-0.03}
DIR=${DIR:-kvt-fskill}
TAG=${TAG:-run}
D=/mnt/$DIR
W=/tmp/fskill

kc_mount "sparseread${MOPTS:+,$MOPTS}" || exit 2
grep ' /mnt ceph ' /proc/mounts | grep -q sparseread ||
    { echo "FSKILL $TAG: the mount has no sparseread option"; exit 2; }
trap 'cd /; rm -rf "$D"; umount /mnt 2>/dev/null' EXIT
mkdir -p "$D" "$W" || exit 2

f=0
while [ $f -lt "$NFILES" ]; do
    dd if=/dev/urandom of="$W/orig.$f" bs="$SIZE" count=1 status=none &&
    dd if="$W/orig.$f" of="$D/file.$f" bs="$SIZE" count=1 oflag=direct status=none ||
        { echo "FSKILL $TAG: cannot write file.$f"; exit 2; }
    f=$((f + 1))
done
sync

reader() {
    local r=$1 f=$(( $1 % NFILES )) end=$(( SECONDS + DURATION ))
    local reads=0 killed=0 errors=0 bad=0 zeros=0 rc
    while [ $SECONDS -lt $end ]; do
        dd if="$D/file.$f" of="$W/read.$r" bs="$SIZE" count=1 iflag=direct status=none &
        echo $! > "$W/pid.$r"
        rc=0
        wait $! || rc=$?
        rm -f "$W/pid.$r"
        if [ $rc -gt 128 ]; then
            killed=$((killed + 1))
            continue
        fi
        reads=$((reads + 1))
        if [ $rc != 0 ]; then
            errors=$((errors + 1))
        elif ! cmp -s "$W/read.$r" "$W/orig.$f"; then
            bad=$((bad + 1))
            cmp -s -n "$SIZE" "$W/read.$r" /dev/zero && zeros=$((zeros + 1))
        fi
    done
    echo "$reads $killed $errors $bad $zeros" > "$W/result.$r"
}

killer() {
    local end=$(( SECONDS + DURATION )) pid
    while [ $SECONDS -lt $end ]; do
        sleep "$KILL_INTERVAL"
        pid=$(cat "$W/pid.$(( RANDOM % READERS ))" 2>/dev/null) || continue
        kill -9 "$pid" 2>/dev/null
    done
}

pids=
r=0
while [ $r -lt "$READERS" ]; do
    # stderr: the shell reports every killed dd
    reader $r 2>/dev/null &
    pids="$pids $!"
    r=$((r + 1))
done
killer &
wait $pids
wait

reads=0 killed=0 errors=0 bad=0 zeros=0
r=0
while [ $r -lt "$READERS" ]; do
    read -r n k e b z < "$W/result.$r" ||
        { echo "FSKILL $TAG: reader $r left no result"; exit 2; }
    reads=$((reads + n)) killed=$((killed + k)) errors=$((errors + e))
    bad=$((bad + b)) zeros=$((zeros + z))
    r=$((r + 1))
done
echo "FSKILL $TAG reads $reads killed $killed errors $errors wrong $bad zeros $zeros"
[ "$bad" = 0 ] || exit 3
[ "$errors" = 0 ] || exit 4
[ "$reads" -gt 0 ] && [ "$killed" -gt 0 ] ||
    { echo "FSKILL $TAG: no read completed, or none was killed"; exit 2; }
exit 0
