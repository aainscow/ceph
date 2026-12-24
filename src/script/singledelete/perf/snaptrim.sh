#!/bin/bash
# Snap trim of many clones in one PG, tracker 85495's recipe: write N 4 KiB
# objects to a 1-PG pool, take a pool snapshot, overwrite every object (N
# clones), remove the snapshot and time the trim. The trim rate falls as
# SnapMapper's tombstones pile up under the prefix it rescans.
#   usage: snaptrim.sh N [N...]    (one pool per N, in turn)
PERF_NAME=${PERF_NAME:-snaptrim}
. "$(dirname "$0")/common.sh"

# clones and state of the pool's only PG
pg_clones() {
  bin/ceph pg ls-by-pool "$1" -f json | python3 -c '
import json, sys
d = json.load(sys.stdin)
p = (d["pg_stats"] if isinstance(d, dict) else d)[0]
print(p["stat_sum"]["num_object_clones"], p["state"])'
}

for n in "$@"; do
  pool=snapt$n
  bin/ceph osd pool create "$pool" 1 1 --autoscale-mode=off > /dev/null
  bin/ceph osd pool application enable "$pool" rados > /dev/null
  wait_clean
  log "$pool: $(fill "$pool" write --count "$n")"
  bin/rados -p "$pool" mksnap s1
  log "$pool: $(fill "$pool" write --count "$n" --seed 2)"
  for i in $(seq 120); do
    read -r clones state < <(pg_clones "$pool")
    [ "$clones" -ge "$n" ] && break
    sleep 1
  done
  log "$pool: $clones clones, $state"
  stats "$pool-before"
  cpu0=$(osd_cpu)
  t0=$(now)
  bin/rados -p "$pool" rmsnap s1
  : > "$OUT/$pool-trim.tsv"
  while :; do
    read -r clones state < <(pg_clones "$pool")
    printf '%s\t%s\t%s\n' "$(since "$t0")" "$clones" "$state" >> "$OUT/$pool-trim.tsv"
    if [ "$clones" -eq 0 ] && [[ $state != *snaptrim* ]]; then
      break
    fi
    if [ "${t0%.*}" -lt $(( $(date +%s) - 7200 )) ]; then
      log "$pool: trim not done after 2 h"
      break
    fi
    sleep 2
  done
  seconds=$(since "$t0")
  cpu=$(awk -v a="$cpu0" -v b="$(osd_cpu)" 'BEGIN {printf "%.1f", b - a}')
  # the trim rate in each tenth of the trim, from the sampled clone counts
  decay=$(awk -v n="$n" '
    { t[NR] = $1; c[NR] = $2 }
    END {
      j = 1
      for (k = 1; k <= 10; k++) {
        target = n - n * k / 10
        while (j < NR && c[j] > target) j++
        if (j > 1 && t[j] > t0) { printf "%s%.0f", sep, (c0 - c[j]) / (t[j] - t0); sep = "," }
        t0 = t[j]; c0 = c[j]
      }
    }' c0="$n" t0=0 "$OUT/$pool-trim.tsv")
  result "pool=$pool clones=$n trim_seconds=$seconds osd_cpu_seconds=$cpu" \
         "objs_per_s=$(awk -v n="$n" -v s="$seconds" 'BEGIN {printf "%.0f", n / s}')" \
         "rate_by_tenth=$decay"
  stats "$pool-after"
  stats "$pool-compacted" --compact
done
