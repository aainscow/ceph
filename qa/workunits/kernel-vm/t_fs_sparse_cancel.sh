#!/usr/bin/env bash
# A sparse read does not come back as zeros, and the kernel logs nothing,
# when other reads on the same OSD sessions are cancelled; and a kernel
# without the fixes does show the problem under the same load.
#
# The kernel client receives sparse-read replies through a state kept per
# OSD session.  finish_request() used to reset that state for whichever
# request finished, from whatever task: a read cancelled from its own task
# (an O_DIRECT reader killed while it waits) reset it under the reply that
# the connection was receiving for another reader, which then completed
# with no extents, as a read of zeros without an error.  The same load
# reaches the messenger's other revoke paths (a use after free on msgr1, a
# warning and a leak with secure mode).
#
# guest/fs-kill-loop.cmd: eight O_DIRECT readers of two 4 MiB files on a
# sparseread mount, one of them killed every 30 ms, for KVT_CANCEL_DURATION
# seconds (240), in each of KVT_CANCEL_MODES (legacy crc secure).
#
# First the kernel under test: every completed read must match its file,
# in every mode, with nothing in the kernel log.  Then, when
# KVT_CANCEL_BASE_REF names a kernel without the fixes (a commit or tag of
# KVT_CANCEL_BASE_REPO; KVT_CANCEL_BASE_SRC for a local tree), that kernel
# is built too and must show wrong data or a kernel report in at least one
# mode: a load that the old kernel survives says nothing about the new one.
# Linux v7.3 is such a kernel.  Without KVT_CANCEL_BASE_REF only the first
# half runs.
set -e
. "$(dirname "$0")/lib.sh"
: "${KVT_CANCEL_BASE_REPO:=$KVT_KERNEL_REPO}"
: "${KVT_CANCEL_BASE_REF:=}"
: "${KVT_CANCEL_BASE_SRC:=}"
: "${KVT_CANCEL_MODES:=legacy crc secure}"
: "${KVT_CANCEL_DURATION:=240}"
KVT_TIMEOUT=$((KVT_CANCEL_DURATION * 3 + 600))
KVT_FAILED=0
kvt_setup
kvt_fs > /dev/null
trap kvt_vm_kill_all EXIT

# run <vm> <mode>: prints the guest's FSKILL lines, returns its status
run() {
    local rc=0
    kvt_vm_run "$1" fs-kill-loop.cmd "MOPTS=ms_mode=$2" "TAG=$1" \
        "DURATION=$KVT_CANCEL_DURATION" > "$KVT_OUT/$1.log" || rc=$?
    grep '^FSKILL' "$KVT_OUT/$1.log" || true
    return $rc
}
# a kernel report from the time of the load, whatever the guest's command
# returned; one from the boot of the old kernel is not this test's problem
splat() {
    sed -n '/KVT-CMD-START/,$p' "$KVT_OUT/$1/console" |
        grep -E -- "$KVT_SPLAT" | grep -vE -- "${KVT_SPLAT_OK:-^\$}" | head -3
}

kvt_log "kernel under test: $KVT_SHA"
for mode in $KVT_CANCEL_MODES; do
    rc=0
    run "fskill-$mode" "$mode" || rc=$?
    [ $rc = 0 ] || kvt_fail "kernel $KVT_SHA, ms_mode=$mode: rc=$rc" \
        "(3 wrong data, 4 failed reads, 99 kernel report)"
done

if [ -z "$KVT_CANCEL_BASE_REF$KVT_CANCEL_BASE_SRC" ]; then
    kvt_log "no KVT_CANCEL_BASE_REF: not shown that an unfixed kernel fails this"
    kvt_end
    exit
fi

# the kernel without the fixes: last, as it replaces the kernel variables
KVT_KERNEL_REPO=$KVT_CANCEL_BASE_REPO
KVT_KERNEL_REF=$KVT_CANCEL_BASE_REF
KVT_KERNEL_SRC=$KVT_CANCEL_BASE_SRC
KVT_SLOT=-base
kvt_kernel_fetch
kvt_kernel_build
kvt_log "kernel without the fixes: $KVT_SHA"
shown=
for mode in $KVT_CANCEL_MODES; do
    rc=0
    run "fskill-base-$mode" "$mode" || rc=$?
    if [ $rc = 3 ]; then
        shown="wrong data with ms_mode=$mode"
    elif [ -n "$(splat "fskill-base-$mode")" ]; then
        shown="a kernel report with ms_mode=$mode (rc=$rc)"
        splat "fskill-base-$mode"
    elif [ $rc != 0 ] && [ $rc != 99 ]; then
        # neither the problem nor a pass: the load did not run
        kvt_fail "kernel $KVT_SHA, ms_mode=$mode: rc=$rc and no kernel report"
    fi
    [ -z "$shown" ] || break
done
if [ -n "$shown" ]; then
    echo "kernel $KVT_SHA shows the problem: $shown"
else
    kvt_fail "kernel $KVT_SHA did not show the problem:" \
        "this run says nothing about the kernel under test"
fi
kvt_end
