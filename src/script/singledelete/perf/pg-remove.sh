#!/bin/bash
# PG removal under client load: fill a 64-PG pool with N 4 KiB objects, run
# 4 KiB random writes on an RBD image, delete the pool after WARM seconds,
# and record the client's IOPS and worst latencies before, during and after
# the OSDs remove the pool's PGs.
#   usage: pg-remove.sh N [SECONDS] [WARM]
PERF_NAME=${PERF_NAME:-pg-remove}
. "$(dirname "$0")/common.sh"
n=${1:-300000}
secs=${2:-900}
warm=${3:-120}

# PGs held by this cluster's OSDs, summed
numpg() {
  local i
  for i in $(bin/ceph osd ls); do
    bin/ceph tell "osd.$i" perf dump osd | python3 -c 'import json, sys; print(json.load(sys.stdin)["osd"]["numpg"])'
  done | awk '{s += $1} END {print s}'
}

bin/ceph osd pool create victim 64 64 --autoscale-mode=off > /dev/null
bin/ceph osd pool application enable victim rados > /dev/null
bin/ceph osd pool create rbd 32 32 --autoscale-mode=off > /dev/null
bin/rbd pool init rbd
bin/rbd create --size 2048 rbd/img
wait_clean
fio_rbd prefill rbd img --rw=write --bs=4M --iodepth=4
result "phase=write $(fill victim write --count "$n")"
wait_clean
size=$(bin/ceph osd pool get victim size -f json | python3 -c 'import json, sys; print(json.load(sys.stdin)["size"])')
before=$(numpg)
target=$((before - 64 * size))
stats before

fio_rbd client rbd img --rw=randwrite --bs=4k --iodepth=16 --time_based --runtime="$secs" &
fio_pid=$!
f0=$(now)
sleep "$warm"
cpu0=$(osd_cpu)
t0=$(now)
rm_at=$(since "$f0")
bin/ceph osd pool rm victim victim --yes-i-really-really-mean-it
: > "$OUT/numpg.tsv"
while :; do
  pgs=$(numpg)
  printf '%s\t%s\n' "$(since "$t0")" "$pgs" >> "$OUT/numpg.tsv"
  [ "$pgs" -le "$target" ] && break
  if [ "${t0%.*}" -lt $(( $(date +%s) - secs )) ]; then
    log "PG removal not done after $secs s ($pgs PGs, target $target)"
    break
  fi
  sleep 2
done
removal=$(since "$t0")
cpu=$(awk -v a="$cpu0" -v b="$(osd_cpu)" 'BEGIN {printf "%.1f", b - a}')
done_at=$(since "$f0")
result "objects=$n pgs_removed=$((before - target)) removal_seconds=$removal osd_cpu_seconds_during=$cpu"
wait "$fio_pid"
python3 "$PERF_DIR/fio_summary.py" "$OUT/client" --window "before:10:${rm_at%.*}" \
    --window "during:${rm_at%.*}:${done_at%.*}" --window "after:${done_at%.*}:$secs" |
  while read -r line; do result "client $line"; done
stats after
