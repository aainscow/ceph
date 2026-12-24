#!/bin/bash
# Sustained 4 KiB random writes to an RBD image on a replicated pool, then
# to one whose data is on a 2+1 EC pool with overwrites. Every write adds a
# PG log entry and trims one; every EC overwrite also makes and removes a
# rollback generation object.
#   usage: rbd-randwrite.sh SECONDS [SIZE_MB] [IODEPTH]
PERF_NAME=${PERF_NAME:-rbd-randwrite}
. "$(dirname "$0")/common.sh"
secs=${1:-900}
size=${2:-2048}
depth=${3:-32}

bin/ceph osd pool create rbd 32 32 --autoscale-mode=off > /dev/null
bin/ceph osd erasure-code-profile set sdperf k=2 m=1 crush-failure-domain=osd
bin/ceph osd pool create ecp 32 32 erasure sdperf --autoscale-mode=off > /dev/null
bin/ceph osd pool set ecp allow_ec_overwrites true
bin/ceph osd pool set ecp allow_ec_optimizations true || log "no allow_ec_optimizations on this build"
bin/rbd pool init rbd
bin/ceph osd pool application enable ecp rbd > /dev/null
bin/rbd create --size "$size" rbd/rep
bin/rbd create --size "$size" --data-pool ecp rbd/ec
wait_clean
for img in rep ec; do
  t0=$(now)
  fio_rbd "prefill-$img" rbd "$img" --rw=write --bs=4M --iodepth=4
  log "prefilled $img ($size MiB) in $(since "$t0") s"
done
wait_clean
stats start
for img in rep ec; do
  cpu0=$(osd_cpu)
  fio_rbd "$img" rbd "$img" --rw=randwrite --bs=4k --iodepth="$depth" --time_based --runtime="$secs"
  cpu=$(awk -v a="$cpu0" -v b="$(osd_cpu)" 'BEGIN {printf "%.1f", b - a}')
  python3 "$PERF_DIR/fio_summary.py" "$OUT/$img" \
      --window "first-60s:0:60" --window "last-60s:$((secs - 60)):$secs" |
    while read -r line; do result "image=$img $line"; done
  result "image=$img osd_cpu_seconds=$cpu"
  stats "after-$img"
done
stats compacted --compact
