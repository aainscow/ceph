#!/bin/bash
# Listing after mass deletes (trackers 63280, 58274): write N 4 KiB objects
# into a 32-PG pool, remove them all, and time `rados ls` (collection_list
# over the tombstones) at intervals while background RBD writes drive
# flushes and compactions. Then recreate and remove the same names, as
# delete-and-recreate churn does, list again, compact, and list once more.
#   usage: delete-list.sh N [BG_SECONDS] [BG_ROUNDS]
PERF_NAME=${PERF_NAME:-delete-list}
. "$(dirname "$0")/common.sh"
n=${1:-500000}
bg=${2:-120}
rounds=${3:-3}

list_time() {
  local i t0 count times=""
  for i in 1 2 3; do
    t0=$(now)
    count=$(bin/rados -p dl ls | wc -l)
    times+="${times:+,}$(since "$t0")"
  done
  result "phase=$1 objects=$count ls_seconds=$times"
}

background() {
  fio_rbd "bg-$1" rbd bg --rw=randwrite --bs=4k --iodepth=4 --rate_iops=2000 \
      --time_based --runtime="$bg"
  python3 "$PERF_DIR/fio_summary.py" "$OUT/bg-$1" | while read -r line; do result "bg=$1 $line"; done
}

bin/ceph osd pool create dl 32 32 --autoscale-mode=off > /dev/null
bin/ceph osd pool application enable dl rados > /dev/null
bin/ceph osd pool create rbd 32 32 --autoscale-mode=off > /dev/null
bin/rbd pool init rbd
bin/rbd create --size 1024 rbd/bg
wait_clean
fio_rbd prefill-bg rbd bg --rw=write --bs=4M --iodepth=4

result "phase=write $(fill dl write --count "$n")"
wait_clean
list_time live
stats live
result "phase=remove $(fill dl remove --count "$n")"
list_time removed-0
for k in $(seq "$rounds"); do
  background "removed-$k"
  list_time "removed-$((k * bg))s"
done
stats removed
result "phase=rewrite $(fill dl write --count "$n" --seed 2)"
result "phase=reremove $(fill dl remove --count "$n")"
list_time reremoved-0
background reremoved-1
list_time "reremoved-${bg}s"
stats reremoved
stats compacted --compact
list_time compacted
