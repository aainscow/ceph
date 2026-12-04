#!/usr/bin/env bash
#
# krbd I/O to pools on CRUSH MSR (multi-step retry) rules.  An MSR rule can
# place several shards or replicas in one failure domain; a client that maps
# a PG differently from the OSDs sends its requests to the wrong OSD or shard,
# and they time out.  Clients without CRUSH_MSR are refused once the map has
# an MSR rule.
#
# MSR_STEP=setup: the 8 OSDs in 4 hosts of 2 (osd_crush_update_on_start off),
# an optimized EC 4+2 pool on an msr_indep rule over 3 hosts x 2 OSDs as the
# data pool of one image per read mode, a replicated size 4 pool on an
# msr_firstn rule over 2 hosts x 2 OSDs with one image per read mode, noout.
# MSR_STEP=io: maps each image with osd_request_timeout, reading from the
# primary and with read_from_replica=balance, and writes, reads back and
# compares a block of each of MSR_OBJS objects.  Fails on an I/O error or on
# wrong data.  With MSR_EXPECT=refused (a kernel without CRUSH_MSR) the map
# must fail instead, with the kernel reporting the missing feature.

set -ex

EC=msrec
REP=msrrep
OBJS=${MSR_OBJS:-32}
RTO=${MSR_REQUEST_TIMEOUT:-60}
BLK=65536
MODES="primary balance"
TMP=$(mktemp -d)
trap 'rm -rf $TMP' EXIT

case ${MSR_STEP:?} in
setup)
    ceph osd set-require-min-compat-client squid
    ceph config set osd osd_crush_update_on_start false
    for h in 1 2 3 4; do
        ceph osd crush add-bucket v$h host
        ceph osd crush move v$h root=default
    done
    for o in $(seq 0 7); do
        ceph osd crush set osd.$o 1.0 root=default host=v$((o / 2 + 1))
    done
    ceph osd erasure-code-profile set msr42 k=4 m=2 crush-failure-domain=host \
        crush-num-failure-domains=3 crush-osds-per-failure-domain=2
    ceph osd pool create $EC 16 16 erasure msr42
    ceph osd pool set $EC allow_ec_optimizations true
    ceph osd pool set $EC allow_ec_overwrites true
    ceph osd pool application enable $EC rbd

    ceph osd getcrushmap -o $TMP/crush
    crushtool -d $TMP/crush -o $TMP/crush.txt
    id=$(ceph osd crush rule dump -f json |
        python3 -c 'import json, sys; print(max(r["rule_id"] for r in json.load(sys.stdin)) + 1)')
    printf 'rule %s {\n\tid %s\n\ttype msr_firstn\n\tstep take default\n\tstep choosemsr 2 type host\n\tstep choosemsr 2 type osd\n\tstep emit\n}\n' \
        $REP $id >> $TMP/crush.txt
    crushtool -c $TMP/crush.txt -o $TMP/crush.new
    ceph osd setcrushmap -i $TMP/crush.new
    ceph osd pool create $REP 16 16 replicated $REP
    ceph osd pool set $REP size 4
    ceph osd pool set $REP min_size 2
    rbd pool init $REP
    for m in $MODES; do
        rbd create $REP/rep-$m --size 512M
        rbd create $REP/ec-$m --size 512M --data-pool $EC
    done
    ceph osd set noout
    ceph osd tree
    ceph osd crush rule dump
    ceph osd pool ls detail
    ;;
io)
    for i in $(seq 60); do
        n=$(ceph pg ls -f json | python3 -c '
import json, sys
d = json.load(sys.stdin)
pgs = d.get("pg_stats", d) if isinstance(d, dict) else d
print(sum(1 for p in pgs if not p["state"].startswith("active")))')
        [ "$n" = 0 ] && break
        sleep 5
    done
    [ "$n" = 0 ]
    # the MSR rules at work: PGs with two OSDs of one host
    for p in $EC $REP; do
        ceph pg ls-by-pool $p -f json | python3 -c '
import json, sys
d = json.load(sys.stdin)
pgs = d.get("pg_stats", d) if isinstance(d, dict) else d
two = 0
for p in pgs:
    up = [o for o in p["up"] if 0 <= o < 8]
    two += len({o // 2 for o in up}) < len(up)
print("%s: %d of %d PGs with two OSDs of one host" % (sys.argv[1], two, len(pgs)))
sys.exit(0 if two else 1)' $p
    done

    for m in $MODES; do
        opts=osd_request_timeout=$RTO
        [ $m = balance ] && opts=$opts,read_from_replica=balance
        for img in rep-$m ec-$m; do
            if [ "${MSR_EXPECT:-}" = refused ]; then
                if sudo rbd device map -o $opts $REP/$img; then
                    echo "a kernel without CRUSH_MSR mapped $img"
                    exit 1
                fi
                sudo dmesg | grep -E 'missing required protocol features|feature set mismatch'
                continue
            fi
            dev=$(sudo rbd device map -o $opts $REP/$img)
            for i in $(seq 0 $((OBJS - 1))); do
                dd if=/dev/urandom of=$TMP/w bs=$BLK count=1
                sudo dd if=$TMP/w of="$dev" bs=$BLK count=1 \
                    seek=$((i * 4194304 / BLK)) oflag=direct
                sudo dd if="$dev" of=$TMP/r bs=$BLK count=1 \
                    skip=$((i * 4194304 / BLK)) iflag=direct
                cmp $TMP/w $TMP/r
                sudo dd if="$dev" of=$TMP/r bs=4096 count=1 \
                    skip=$((i * 4194304 / 4096)) iflag=direct
                cmp -n 4096 $TMP/w $TMP/r
            done
            sudo rbd device unmap "$dev"
        done
    done
    ;;
*)
    echo "unknown MSR_STEP $MSR_STEP"
    exit 1
    ;;
esac

echo OK
