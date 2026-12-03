#!/usr/bin/env bash
#
# krbd I/O to the PGs of an optimized EC pool whose pg_temp is in
# primary-first order: the monitors keep such a pg_temp with the shards that
# can be primary first and the others after them.  A client without
# SERVER_TENTACLE names the position of the primary in that order as the
# shard of its requests and the OSD translates it; a client with
# SERVER_TENTACLE names the shard itself.  A client that gets this wrong
# sends its requests to a shard that the primary does not have, and they
# time out.
#
# PF_STEP=setup (every OSD up): an optimized EC 2+1 pool (shard 1 can't be
# primary) as the data pool of one image per read mode, and noout.  The suite
# then stops osd.0: the PGs that had shard 0 on it get a primary-first
# pg_temp, with their primary on shard 2.
# PF_STEP=io: maps each image with osd_request_timeout, reading from the
# primary and with read_from_replica=balance (EC direct and split reads), and
# writes, reads back and compares a block of each of PF_OBJS objects.  Fails
# on an I/O error, on wrong data, and if none of the objects is in a PG whose
# primary is off shard 0.

set -ex

POOL=pfopt
RPOOL=pfrep
OBJS=${PF_OBJS:-64}
RTO=${PF_REQUEST_TIMEOUT:-60}
BLK=65536
MODES="primary balance"

case ${PF_STEP:?} in
setup)
    ceph osd pool create $RPOOL 8
    rbd pool init $RPOOL
    ceph osd erasure-code-profile set pf21 k=2 m=1 crush-failure-domain=osd
    ceph osd pool create $POOL 16 16 erasure pf21
    ceph osd pool set $POOL allow_ec_optimizations true
    ceph osd pool set $POOL allow_ec_overwrites true
    ceph osd pool application enable $POOL rbd
    for m in $MODES; do
        rbd create $RPOOL/img-$m --size 512M --data-pool $POOL
    done
    ceph osd set noout
    ceph osd pool ls detail
    ;;
io)
    for i in $(seq 60); do
        n=$(ceph pg ls-by-pool $POOL -f json | python3 -c '
import json, sys
d = json.load(sys.stdin)
pgs = d.get("pg_stats", d) if isinstance(d, dict) else d
print(sum(1 for p in pgs if not p["state"].startswith("active")))')
        [ "$n" = 0 ] && break
        sleep 5
    done
    [ "$n" = 0 ]
    ceph osd dump | grep -E '^(pg_temp|primary_temp|osd\.0 )' || true
    ceph pg ls-by-pool $POOL

    TMP=$(mktemp -d)
    trap 'rm -rf $TMP' EXIT
    for m in $MODES; do
        opts=osd_request_timeout=$RTO
        [ $m = balance ] && opts=$opts,read_from_replica=balance
        dev=$(sudo rbd device map -o $opts $RPOOL/img-$m)
        prefix=$(rbd info $RPOOL/img-$m --format json |
            python3 -c 'import json, sys; print(json.load(sys.stdin)["block_name_prefix"])')
        off=0
        for i in $(seq 0 $((OBJS - 1))); do
            obj=$(printf '%s.%016x' "$prefix" "$i")
            if ceph osd map $POOL "$obj" -f json | python3 -c '
import json, sys
m = json.load(sys.stdin)
sys.exit(0 if m["acting"][0] != m["acting_primary"] else 1)'; then
                off=$((off + 1))
            fi
            dd if=/dev/urandom of=$TMP/w bs=$BLK count=1
            sudo dd if=$TMP/w of="$dev" bs=$BLK count=1 \
                seek=$((i * 4194304 / BLK)) oflag=direct
            sudo dd if="$dev" of=$TMP/r bs=$BLK count=1 \
                skip=$((i * 4194304 / BLK)) iflag=direct
            cmp $TMP/w $TMP/r
            # one chunk: an EC direct read under balance
            sudo dd if="$dev" of=$TMP/r bs=4096 count=1 \
                skip=$((i * 4194304 / 4096)) iflag=direct
            cmp -n 4096 $TMP/w $TMP/r
        done
        sudo rbd device unmap "$dev"
        echo "$m: $off of $OBJS objects in PGs with the primary off shard 0"
        [ $off -gt 0 ]
    done
    ;;
*)
    echo "unknown PF_STEP $PF_STEP"
    exit 1
    ;;
esac

echo OK
