#!/usr/bin/env bash
# The runner itself, without a cluster: a guest boots and returns its
# command's status, a kernel warning fails a run that otherwise passed, the
# host can wait for the guest and answer it, and a hung guest times out.
set -e
. "$(dirname "$0")/lib.sh"
KVT_NO_CLUSTER=1 kvt_setup

t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
expect() {
    local want=$1 rc=0
    shift
    "$@" || rc=$?
    [ "$rc" = "$want" ] || { echo "FAIL: '$*' returned $rc, expected $want"; exit 1; }
}

echo 'uname -r; ls /sys/kernel/debug/ceph' > "$t/ok"
expect 0 kvt_vm_run st-ok "$t/ok"

echo 'exit "$WANT"' > "$t/rc"
expect 3 kvt_vm_run st-rc "$t/rc" WANT=3

echo 'echo "WARNING: CPU: 0 PID: 1 at kernel-vm selftest" > /dev/kmsg; sleep 1' > "$t/warn"
expect 99 kvt_vm_run st-warn "$t/warn"
KVT_SPLAT_OK='kernel-vm selftest' expect 0 kvt_vm_run st-warn-ok "$t/warn"

cat > "$t/talk" <<'END'
kc_mark READY
got=$(kc_wait_host 120) || { echo "nothing from the host"; exit 1; }
echo "host said: $got"
[ "$got" = "go 42" ]
END
kvt_vm_start st-talk "$t/talk"
kvt_vm_wait_mark st-talk 'KVT-MARK READY' 300
kvt_vm_send st-talk "go 42"
expect 0 kvt_vm_wait st-talk

echo 'sleep 100000' > "$t/hang"
KVT_TIMEOUT=${KVT_SELFTEST_TIMEOUT:-120} expect 124 kvt_vm_run st-hang "$t/hang"

echo "kernel-vm selftest OK"
