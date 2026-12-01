#!/usr/bin/env bash
# Remove the kernel tree and builds: a job's last workunit.
. "$(dirname "$0")/lib.sh"
rm -rf "$KVT_CACHE"
