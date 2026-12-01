#!/usr/bin/env bash
# Fetch and build the kernel under test and the guest's initramfs.  The
# other kernel-vm workunits do this themselves when it has not been done;
# as a job's first workunit it keeps the build apart from the tests.
set -e
. "$(dirname "$0")/lib.sh"
KVT_NO_CLUSTER=1 kvt_setup
echo "kernel-vm: $KVT_SHA ($KVT_FLAVOUR) built: $(strings "$KVT_KERNEL" | grep -m1 '^[0-9]\+\.[0-9]\+.*#')"
