# Sourced by the single delete performance workloads. Run them from a
# vstart build dir with CEPH_CONF set. Results go to
# $CQ_RUN_DIR/perf/$PERF_NAME (or $VSTART_DEST, or .): RESULT lines in
# results.txt and on stdout, events.txt, and per-phase stats/.
set -euo pipefail
: "${PERF_NAME:?}"
OUT=${CQ_RUN_DIR:-${VSTART_DEST:-$PWD}}/perf/$PERF_NAME
mkdir -p "$OUT"
PERF_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SD_DIR=$(dirname "$PERF_DIR")
export LD_LIBRARY_PATH=$PWD/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}

now() { date +%s.%N; }
since() { awk -v a="$1" -v b="$(now)" 'BEGIN {printf "%.1f", b - a}'; }
log() { echo "$(date -u +%T) $*" | tee -a "$OUT/events.txt"; }
result() { echo "RESULT $PERF_NAME $*" | tee -a "$OUT/results.txt"; }

osd_pids() { pgrep -f "osd -i [0-9]+ -c $CEPH_CONF" || true; }

# user + system CPU seconds of this cluster's OSDs
osd_cpu() {
  local tck
  tck=$(getconf CLK_TCK)
  for p in $(osd_pids); do sed 's/^.*) //' "/proc/$p/stat"; done |
    awk -v t="$tck" '{s += $12 + $13} END {printf "%.1f\n", s / t}'
}

all_clean() {
  bin/ceph pg stat -f json | python3 -c '
import json, sys
d = json.load(sys.stdin)
d = d.get("pg_summary", d)
clean = sum(s["num"] for s in d.get("num_pg_by_state", []) if s["name"] == "active+clean")
sys.exit(0 if d.get("num_pgs") and clean == d["num_pgs"] else 1)'
}

wait_clean() {
  local i
  for i in $(seq 600); do
    all_clean && return 0
    sleep 1
  done
  log "PGs not clean after 600 s: $(bin/ceph pg stat)"
  return 1
}

# stats PHASE [--compact]: every OSD's LSM statistics (when the build has
# them) and perf counters, and the OSDs' CPU time
stats() {
  local d=$OUT/stats/$1 t0 i
  mkdir -p "$d"
  if [ "${2:-}" = --compact ]; then
    t0=$(now)
    for i in $(bin/ceph osd ls); do bin/ceph tell "osd.$i" compact > /dev/null; done
    result "phase=$1 compact_seconds=$(since "$t0")"
  fi
  for i in $(bin/ceph osd ls); do
    bin/ceph tell "osd.$i" dump_objectstore_lsm_stats > "$d/osd.$i.lsm.json" 2> /dev/null ||
      rm -f "$d/osd.$i.lsm.json"
    bin/ceph tell "osd.$i" perf dump > "$d/osd.$i.perf.json"
  done
  osd_cpu > "$d/osd_cpu"
  bin/ceph osd df -f json > "$d/osd-df.json"
  python3 "$SD_DIR/lsm_summary.py" "$d" > "$d/summary.txt" 2>&1 || true
  log "stats $1: osd cpu $(cat "$d/osd_cpu") s"
}

fill() { python3 "$PERF_DIR/fill.py" "$@"; }

# fio_rbd NAME POOL IMAGE ARGS...: one fio run on a librbd image, with JSON
# output and per-second IOPS and maximum completion latency logs
fio_rbd() {
  local name=$1 pool=$2 image=$3
  shift 3
  fio --name="$name" --ioengine=rbd --clientname=admin --pool="$pool" --rbdname="$image" \
      --direct=1 --randrepeat=1 --output-format=json --output="$OUT/$name.json" \
      --write_iops_log="$OUT/$name" --write_lat_log="$OUT/$name" --log_avg_msec=1000 \
      --log_max_value=1 "$@" > /dev/null
}
