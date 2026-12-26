# Library of the kernel-vm workunits: build a kernel client from a
# ceph-client ref on this node, boot it under QEMU and run commands in the
# guest against the cluster that `ceph` reaches from here.  See README.rst.

KVT_HOME=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

: "${KVT_KERNEL_REPO:=https://github.com/ceph/ceph-client.git}"
: "${KVT_KERNEL_REF:=testing}"
: "${KVT_KERNEL_SRC:=}"
: "${KVT_FLAVOUR:=debug}"
: "${KVT_CACHE:=/var/tmp/kernel-vm}"
: "${KVT_OUT:=${TESTDIR:+$TESTDIR/archive/kernel-vm}}"
: "${KVT_OUT:=$PWD/kernel-vm-out}"
: "${KVT_JOBS:=$(nproc)}"
: "${KVT_MEM:=2048}"
: "${KVT_SMP:=2}"
: "${KVT_TIMEOUT:=900}"
: "${KVT_NAME:=admin}"
: "${KVT_ACCEL:=}"
: "${KVT_LOGLEVEL:=5}"
KVT_VMS=

# Kernel log lines that fail a run, whatever the guest command returned.
KVT_SPLAT='WARNING: |BUG: |KASAN: |UBSAN: |Oops: |general protection fault|kernel BUG at|Kernel panic|blocked for more than|possible circular locking|possible recursive locking|suspicious RCU usage|refcount_t: |list_(add|del) corruption|unreferenced object'

kvt_log() { echo "kernel-vm: $*" >&2; }
kvt_die() { kvt_log "$*"; exit 1; }

kvt_qemu() {
    local q
    for q in "${KVT_QEMU:-}" qemu-system-x86_64 /usr/libexec/qemu-kvm qemu-kvm; do
        [ -n "$q" ] && command -v "$q" && return 0
    done
    kvt_die "no QEMU found (qemu-kvm or qemu-system-x86)"
}

# The kernel tree: KVT_KERNEL_SRC as it is, or KVT_KERNEL_REF of
# KVT_KERNEL_REPO fetched without history.  Sets KVT_SRC and KVT_SHA.
# A test that needs a second kernel (one without a fix) sets KVT_SLOT to
# give it a source tree of its own; the kernel under test keeps its tree.
kvt_kernel_fetch() {
    local slot=${KVT_SLOT:-}
    if [ -n "$KVT_KERNEL_SRC" ]; then
        KVT_SRC=$KVT_KERNEL_SRC
    else
        KVT_SRC=$KVT_CACHE/src$slot
        mkdir -p "$KVT_SRC"
        [ -d "$KVT_SRC/.git" ] || git -C "$KVT_SRC" init -q
        # once: a branch that moves during a job must not change the kernel
        if [ "$(cat "$KVT_CACHE/fetched$slot" 2>/dev/null)" != "$KVT_KERNEL_REPO $KVT_KERNEL_REF" ]; then
            git -C "$KVT_SRC" fetch -q --depth 1 "$KVT_KERNEL_REPO" "$KVT_KERNEL_REF" ||
                kvt_die "cannot fetch $KVT_KERNEL_REF from $KVT_KERNEL_REPO"
            git -C "$KVT_SRC" checkout -q -f FETCH_HEAD
            echo "$KVT_KERNEL_REPO $KVT_KERNEL_REF" > "$KVT_CACHE/fetched$slot"
        fi
    fi
    KVT_SHA=$(git -C "$KVT_SRC" rev-parse --short=12 HEAD 2>/dev/null) || KVT_SHA=local
}

# kvt_kernel_has <ERE>: the kernel under test has this in its Ceph sources.
# For a test to say that a feature is missing, not that it is broken.
kvt_kernel_has() {
    grep -rqE -- "$1" "$KVT_SRC/include/linux/ceph" "$KVT_SRC/net/ceph"
}

kvt_need_direct_reads() {
    kvt_kernel_has CEPH_OSD_FLAG_EC_DIRECT_READ ||
        kvt_die "kernel $KVT_SHA has no EC direct reads"
}

# Build bzImage for KVT_SRC.  Sets KVT_BUILD and KVT_KERNEL.
kvt_kernel_build() {
    local frags f opt
    [ "$(uname -m)" = x86_64 ] || kvt_die "only x86_64 is supported"
    KVT_BUILD=$KVT_CACHE/build-$KVT_SHA-$KVT_FLAVOUR
    [ -z "${KVT_CONFIG_EXTRA:-}" ] ||
        KVT_BUILD=$KVT_BUILD-$(cat $KVT_CONFIG_EXTRA | md5sum | cut -c1-8)
    KVT_KERNEL=$KVT_BUILD/arch/x86/boot/bzImage
    [ -f "$KVT_BUILD/kvt-built" ] && return 0

    mkdir -p "$KVT_BUILD"
    frags=("$KVT_HOME/kernel.config")
    [ "$KVT_FLAVOUR" = debug ] && frags+=("$KVT_HOME/debug.config")
    for f in ${KVT_CONFIG_EXTRA:-}; do frags+=("$f"); done
    {
        make -C "$KVT_SRC" O="$KVT_BUILD" x86_64_defconfig kvm_guest.config &&
        (cd "$KVT_SRC" && scripts/kconfig/merge_config.sh -m -O "$KVT_BUILD" \
            "$KVT_BUILD/.config" "${frags[@]}") &&
        make -C "$KVT_SRC" O="$KVT_BUILD" olddefconfig
    } > "$KVT_BUILD/config.log" 2>&1 ||
        { tail -20 "$KVT_BUILD/config.log" >&2; kvt_die "kernel configuration failed"; }
    for f in "${frags[@]}"; do
        for opt in $(sed -n 's/^\(CONFIG_[A-Za-z0-9_]*=[ym]\)$/\1/p' "$f"); do
            grep -qx "$opt" "$KVT_BUILD/.config" ||
                kvt_die "$opt (from $(basename "$f")) did not make it into the config"
        done
    done
    kvt_log "building $KVT_SHA ($KVT_FLAVOUR) with -j$KVT_JOBS"
    make -C "$KVT_SRC" O="$KVT_BUILD" -j"$KVT_JOBS" bzImage \
        > "$KVT_BUILD/build.log" 2>&1 ||
        { tail -30 "$KVT_BUILD/build.log" >&2; kvt_die "kernel build failed"; }
    touch "$KVT_BUILD/kvt-built"
}

_kvt_copy() {
    local stage=$1 p=$2
    [ -e "$stage$p" ] && return 0
    mkdir -p "$stage$(dirname "$p")"
    cp -L "$p" "$stage$p"
}

# Copy a program to <stage><dest> with the libraries it loads; for a script,
# its interpreter too (some distributions ship coreutils as one binary
# behind "#!/usr/bin/coreutils" stubs).
_kvt_add() {
    local stage=$1 p=$2 dest=$3 lib interp
    [ -e "$stage$dest" ] && return 0
    mkdir -p "$stage$(dirname "$dest")"
    cp -L "$p" "$stage$dest"
    if [ "$(head -c 2 "$p")" = '#!' ]; then
        interp=$(head -n 1 "$p" | sed 's/^#! *//; s/ .*//')
        [ -x "$interp" ] && _kvt_add "$stage" "$interp" "$interp"
        return 0
    fi
    for lib in $(ldd "$p" 2>/dev/null |
                 awk '$2 == "=>" && $3 ~ /^\// { print $3 } $1 ~ /^\// { print $1 }'); do
        _kvt_copy "$stage" "$lib"
    done
}

# The guest's userspace: this node's bash and tools with the libraries they
# need.  It holds nothing from the kernel, so one image serves every build.
kvt_initrd_base() {
    local stage prog p
    local need="bash cat cp mv rm ls ln mkdir rmdir sleep sync dd md5sum
        sha256sum cmp head tail cut tr sort uniq wc seq date stat truncate od
        tee env timeout grep sed awk mount umount dmesg blockdev ip stty find
        xargs basename dirname expr touch chmod ps df du mktemp uname"
    local want="setfattr getfattr fio xfs_io mkfs.ext4 fallocate hexdump fsx
        strace"

    KVT_INITRD_BASE=$KVT_CACHE/base.cpio.gz
    [ -f "$KVT_INITRD_BASE" ] && return 0
    stage=$(mktemp -d "$KVT_CACHE/stage.XXXXXX")
    mkdir -p "$stage"/usr/{bin,sbin,lib,lib64} "$stage"/{etc,kvt}
    ln -s usr/bin "$stage/bin"
    ln -s usr/sbin "$stage/sbin"
    ln -s usr/lib "$stage/lib"
    ln -s usr/lib64 "$stage/lib64"
    for prog in $need $want; do
        p=$(type -P "$prog") || {
            case " $need " in *" $prog "*) rm -rf "$stage"; kvt_die "$prog is not installed" ;; esac
            continue
        }
        _kvt_add "$stage" "$p" "/usr/bin/$prog"
    done
    ln -s bash "$stage/usr/bin/sh"
    (cd "$stage" && find . -mindepth 1 | cpio -o -H newc -R 0:0 --quiet) |
        gzip > "$KVT_INITRD_BASE.tmp"
    mv "$KVT_INITRD_BASE.tmp" "$KVT_INITRD_BASE"
    rm -rf "$stage"
}

# What the guest needs to know about the cluster.  Without a cluster
# (KVT_NO_CLUSTER) the guest boots with nothing to mount or map.
kvt_cluster_env() {
    [ -n "${KVT_MON_V2:-}${KVT_MON_V1:-}" ] && return 0
    [ -n "${KVT_NO_CLUSTER:-}" ] && { KVT_MON_V1= KVT_MON_V2= KVT_SECRET= KVT_FSID=; return 0; }
    local dump
    dump=$(ceph mon dump -f json 2>/dev/null) || kvt_die "ceph mon dump failed"
    KVT_MON_V1=$(echo "$dump" | python3 -c '
import json, sys
t = sys.argv[1]
print(",".join(a["addr"] for m in json.load(sys.stdin)["mons"]
               for a in m["public_addrs"]["addrvec"] if a["type"] == t))' v1)
    KVT_MON_V2=$(echo "$dump" | python3 -c '
import json, sys
t = sys.argv[1]
print(",".join(a["addr"] for m in json.load(sys.stdin)["mons"]
               for a in m["public_addrs"]["addrvec"] if a["type"] == t))' v2)
    KVT_SECRET=$(ceph auth get-key "client.$KVT_NAME") ||
        kvt_die "no key for client.$KVT_NAME"
    KVT_FSID=$(ceph fsid)
}

# Everything a test needs before its first VM.
kvt_setup() {
    mkdir -p "$KVT_CACHE" "$KVT_OUT"
    kvt_kernel_fetch
    kvt_kernel_build
    kvt_initrd_base
    kvt_cluster_env
    [ -n "${KVT_NO_CLUSTER:-}" ] || KVT_OSDS_UP=$(kvt_up_osds)
    KVT_QEMU=$(kvt_qemu)
    # as the qemu task does: a node's /dev/kvm can lack its udev permissions
    if [ -e /dev/kvm ] && [ ! -w /dev/kvm ]; then
        sudo -n udevadm control --reload 2>/dev/null || true
        sudo -n udevadm trigger /dev/kvm 2>/dev/null || true
        [ -w /dev/kvm ] || sudo -n chmod 666 /dev/kvm 2>/dev/null || true
    fi
}

_kvt_sq() { local s=${1//\'/\'\\\'\'}; printf "'%s'" "$s"; }

# kvt_vm_start <vm> <command file>... [VAR=value...]
# Boots a guest in the background.  A command file is a path, or a name
# under guest/; several are run one after the other.  VAR=value pairs are
# set in the guest before the commands run.  The guest's console is
# $KVT_OUT/<vm>/console; its initramfs, which holds the key, stays in the
# cache.
kvt_vm_start() {
    local vm=$1 d=$KVT_OUT/$1 r=$KVT_CACHE/run/$1 a f accel
    shift
    rm -rf "$d" "$r"
    mkdir -p "$d" "$r/root/kvt"
    cp "$KVT_HOME/guest/init" "$r/root/init"
    chmod 755 "$r/root/init"
    cp "$KVT_HOME/guest/lib.sh" "$r/root/kvt/lib.sh"
    {
        echo "KVT_MON_V1=$(_kvt_sq "$KVT_MON_V1")"
        echo "KVT_MON_V2=$(_kvt_sq "$KVT_MON_V2")"
        echo "KVT_NAME=$(_kvt_sq "$KVT_NAME")"
        echo "KVT_SECRET=$(_kvt_sq "$KVT_SECRET")"
        echo "KVT_FSID=$(_kvt_sq "$KVT_FSID")"
        echo "KVT_MS_MODE=$(_kvt_sq "${KVT_MS_MODE:-}")"
    } > "$r/root/kvt/env"
    : > "$r/root/kvt/cmd"
    for a in "$@"; do
        case "$a" in
            [A-Za-z_]*=*)
                echo "${a%%=*}=$(_kvt_sq "${a#*=}")" >> "$r/root/kvt/env" ;;
            *)
                f=$a
                [ -f "$f" ] || f=$KVT_HOME/guest/$a
                [ -f "$f" ] || kvt_die "no command file $a"
                cat "$f" >> "$r/root/kvt/cmd" ;;
        esac
    done
    (cd "$r/root" && find . -mindepth 1 | cpio -o -H newc -R 0:0 --quiet) |
        gzip > "$r/run.cpio.gz"
    cat "$KVT_INITRD_BASE" "$r/run.cpio.gz" > "$r/initrd"
    mkfifo "$r/ctl.in" "$r/ctl.out"

    # QEMU takes the first accelerator that works
    if [ "${KVT_ACCEL:-kvm}" = kvm ] && [ -w /dev/kvm ]; then
        accel=(-accel kvm -accel tcg,thread=multi -cpu max)
    else
        accel=(-accel tcg,thread=multi -cpu max)
    fi
    (
        set +e +o pipefail
        timeout -k 10 "$KVT_TIMEOUT" "$KVT_QEMU" "${accel[@]}" -M q35 \
            -smp "$KVT_SMP" -m "$KVT_MEM" \
            -display none -vga none -monitor none -no-reboot \
            -serial stdio -chardev "pipe,id=ctl,path=$r/ctl" -serial chardev:ctl \
            -kernel "$KVT_KERNEL" -initrd "$r/initrd" \
            -append "console=ttyS0 panic=-1 loglevel=$KVT_LOGLEVEL ${KVT_APPEND:-}" \
            -netdev user,id=n0 -device virtio-net-pci,netdev=n0 \
            < /dev/null 2>&1 | sed -u 's/\r//' > "$d/console"
        echo "${PIPESTATUS[0]}" > "$d/qemu.rc"
    ) > "$d/runner.log" 2>&1 &
    echo $! > "$r/pid"
    KVT_VMS="$KVT_VMS $vm"
    kvt_log "$vm: started (${accel[1]}), console $d/console"
}

kvt_vm_running() {
    [ ! -f "$KVT_OUT/$1/qemu.rc" ]
}

# kvt_vm_wait_mark <vm> <regex> [seconds]: wait for a console line.
kvt_vm_wait_mark() {
    local d=$KVT_OUT/$1 re=$2 t=${3:-300} end
    end=$(( $(date +%s) + t ))
    while ! grep -qE -- "$re" "$d/console" 2>/dev/null; do
        if ! kvt_vm_running "$1"; then
            grep -qE -- "$re" "$d/console" && return 0
            kvt_log "$1: guest ended before '$re'"
            return 1
        fi
        [ "$(date +%s)" -lt "$end" ] || { kvt_log "$1: no '$re' after ${t}s"; return 1; }
        sleep 1
    done
}

# kvt_vm_send <vm> <line>: a line for the guest's kc_wait_host.
kvt_vm_send() {
    kvt_vm_running "$1" || { kvt_log "$1: not running"; return 1; }
    timeout 10 bash -c 'echo "$1" > "$2"' _ "$2" "$KVT_CACHE/run/$1/ctl.in"
}

# kvt_vm_kill <vm>: power the guest off under its feet.
kvt_vm_kill() {
    local pid
    pid=$(cat "$KVT_CACHE/run/$1/pid" 2>/dev/null) || return 0
    pkill -P "$pid" -x timeout 2>/dev/null || true
    while kvt_vm_running "$1" && kill -0 "$pid" 2>/dev/null; do sleep 0.2; done
    return 0
}

# kvt_vm_kill_all: every guest of this test that still runs.  First thing
# in a test's cleanup, before the pools under the guests go.
kvt_vm_kill_all() {
    local vm
    for vm in $KVT_VMS; do
        kvt_vm_running "$vm" && kvt_vm_kill "$vm"
    done
    return 0
}

# kvt_vm_wait <vm>: wait for the guest to end.  Returns the guest command's
# status, 124 on a timeout, 125 if the guest died, and 99 if the command
# passed but the kernel logged one of KVT_SPLAT (KVT_SPLAT_OK: a regex of
# such lines that a test expects).
kvt_vm_wait() {
    local vm=$1 d=$KVT_OUT/$1 rc qrc splat pid
    pid=$(cat "$KVT_CACHE/run/$1/pid")
    while kvt_vm_running "$vm" && kill -0 "$pid" 2>/dev/null; do sleep 0.5; done
    qrc=$(cat "$d/qemu.rc" 2>/dev/null)
    rc=$(sed -n 's/.*KVT-EXIT rc=\([0-9]*\).*/\1/p' "$d/console" | head -1)
    if [ -z "$rc" ]; then
        if [ "$qrc" = 124 ] || [ "$qrc" = 137 ]; then
            kvt_log "$vm: TIMEOUT after ${KVT_TIMEOUT}s"
            rc=124
        else
            kvt_log "$vm: the guest did not finish (qemu rc=$qrc)"
            rc=125
        fi
        tail -30 "$d/console" >&2
    fi
    splat=$(grep -E -- "$KVT_SPLAT" "$d/console" |
            grep -vE -- "${KVT_SPLAT_OK:-^\$}" | head -5)
    if [ -n "$splat" ]; then
        kvt_log "$vm: the guest kernel logged:"
        echo "$splat" >&2
        [ "$rc" = 0 ] && rc=99
    fi
    kvt_log "$vm: rc=$rc"
    return "$rc"
}

# kvt_vm_run <vm> <command file>... [VAR=value...]: start and wait, with the
# guest's output from its command on.
kvt_vm_run() {
    local vm=$1 rc
    kvt_vm_start "$@"
    kvt_vm_wait "$vm"
    rc=$?
    sed -n '/KVT-CMD-START/,$p' "$KVT_OUT/$vm/console"
    return $rc
}

# ---- the cluster side of a test ----

# kvt_keep_op_history: the OSDs keep the ops from here on (kvt_osd_ops,
# kvt_ops.py, kvt_mig.py snap) and forget those before.  An OSD at its limit
# keeps its longest ops: what a fill, a migration or an earlier test left
# in a history keeps out the short reads a test wants to see.
kvt_keep_op_history() {
    local osd
    ceph tell 'osd.*' injectargs --osd_op_history_size=0 > /dev/null 2>&1 ||
        kvt_die "cannot empty the OSDs' op histories"
    for osd in $(ceph osd ls); do
        # a dump trims the history to its size
        ceph tell "osd.$osd" dump_historic_ops > /dev/null 2>&1 || true
    done
    ceph tell 'osd.*' injectargs --osd_op_history_size=20000 \
        --osd_op_history_duration=3600 > /dev/null 2>&1 ||
        kvt_die "cannot set the size of the OSDs' op histories"
}

kvt_up_osds() {
    ceph osd stat -f json |
        python3 -c 'import json, sys; print(json.load(sys.stdin)["num_up_osds"])'
}

kvt_down_osds() {
    ceph osd dump -f json | python3 -c '
import json, sys
print(" ".join("osd.%d" % o["osd"] for o in json.load(sys.stdin)["osds"] if not o["up"]))'
}

# Pools are made with the autoscaler off (--autoscale-mode=off), not set so
# afterwards: if it wakes in between, it raises a pool of 8 PGs to 32.

# kvt_ec_pool <pool> <k> <m> [stripe_unit] [application] [pg_num]: an EC
# pool with overwrites and EC optimizations (what direct and split reads
# need), failure domain osd.  The chunk size is 4096 unless given, so a
# test's offsets mean the same on every cluster.
kvt_ec_pool() {
    local pool=$1 k=$2 m=$3 su=${4:-4096} app=${5:-rbd} pgs=${6:-8} up
    # its PGs would never become active, and the first write would hang
    up=$(kvt_up_osds)
    [ "$up" -ge $((k + m)) ] ||
        kvt_die "pool $pool is EC $k+$m and needs $((k + m)) OSDs: $up are up"
    ceph osd erasure-code-profile set "kvt-$pool" k="$k" m="$m" \
        crush-failure-domain=osd stripe_unit="$su" > /dev/null
    ceph osd pool create "$pool" "$pgs" "$pgs" erasure "kvt-$pool" \
        --autoscale-mode=off > /dev/null
    ceph osd pool set "$pool" allow_ec_overwrites true > /dev/null
    ceph osd pool set "$pool" allow_ec_optimizations true > /dev/null
    ceph osd pool application enable "$pool" "$app" > /dev/null
    ceph osd pool ls detail | grep "'$pool'" | grep -q split_reads ||
        kvt_die "pool $pool lacks the split_reads flag: this Ceph offers clients no EC direct reads"
}

# kvt_rep_pool <pool> [size]
kvt_rep_pool() {
    ceph osd pool create "$1" 8 8 replicated --autoscale-mode=off > /dev/null
    [ -z "${2:-}" ] || ceph osd pool set "$1" size "$2" > /dev/null
    ceph osd pool application enable "$1" rbd > /dev/null
}

kvt_pool_rm() {
    ceph osd pool rm "$1" "$1" --yes-i-really-really-mean-it > /dev/null 2>&1 || true
    ceph osd erasure-code-profile rm "kvt-$1" > /dev/null 2>&1 || true
}

# kvt_image <meta pool> <image> <size> [data pool]: prints the prefix of the
# image's data objects.
kvt_image() {
    local prefix
    rbd create --size "$3" ${4:+--data-pool "$4"} "$1/$2" || return 1
    prefix=$(rbd info "$1/$2" | sed -n 's/.*block_name_prefix: //p')
    [ -n "$prefix" ] || return 1
    echo "$prefix"
}

# kvt_settle <pool>: write to every PG of the pool, so that the shards hear
# that the writes before this committed and serve direct reads of them.  See
# kvt_osd_ops.  A fixed number of writes, 32 for each PG: a burst as long as
# a fast cluster takes fills the OSDs' op histories, which then drop the
# shortest ops, the reads a test wants to see.
kvt_settle() {
    local n
    n=$(ceph osd pool get "$1" pg_num | awk '{ print $2 }')
    rados -p "$1" bench 60 write -b 4096 -t 8 --max-objects $((n * 32)) \
        --no-cleanup > /dev/null 2>&1 || kvt_die "cannot write filler to pool $1"
}

# kvt_settle_start <pool> / kvt_settle_stop: the same about once a second,
# for a test whose guest writes and reads at once.
kvt_settle_start() {
    local n
    n=$(ceph osd pool get "$1" pg_num | awk '{ print $2 }')
    ( trap 'kill $w 2>/dev/null; exit 0' TERM
      while :; do
          rados -p "$1" bench 60 write -b 4096 -t 2 --max-objects $((n * 4)) \
              --no-cleanup > /dev/null 2>&1 &
          w=$!
          wait $w || true
          sleep 1 &
          w=$!
          wait $w || true
      done ) &
    KVT_SETTLE_PID=$!
}

kvt_settle_stop() {
    [ -n "${KVT_SETTLE_PID:-}" ] || return 0
    # under set -e: none of these may end the test
    kill "$KVT_SETTLE_PID" 2>/dev/null || true
    wait "$KVT_SETTLE_PID" 2>/dev/null || true
    KVT_SETTLE_PID=
}

kvt_wait_clean() {
    local t=${1:-300} end
    end=$(( $(date +%s) + t ))
    until ceph pg stat -f json | python3 -c '
import json, sys
s = json.load(sys.stdin)["pg_summary"]
clean = sum(x["num"] for x in s["num_pg_by_state"] if x["name"].startswith("active+clean"))
sys.exit(0 if clean == s["num_pgs"] else 1)'; do
        [ "$(date +%s)" -lt "$end" ] || { kvt_log "not clean after ${t}s"; ceph -s >&2; return 1; }
        sleep 2
    done
}

# kvt_osd_ops <object prefix>: the client ops on those objects that each OSD
# remembers, one per line: "<osd> <object> <flags> <ops> served|bounced".
# Flags the OSD has no name for show as "???": the kernel's sub-reads of a
# split read carry two of its own.
# A shard that cannot serve a read yet (it has not heard that the object's
# last write committed) bounces it with EAGAIN before starting on it; the
# op is in its history all the same, with its flags.
kvt_osd_ops() {
    local prefix=$1 osd
    for osd in $(ceph osd ls); do
        ceph tell "osd.$osd" dump_historic_ops 2>/dev/null |
        python3 -c '
import json, re, sys
osd, prefix = sys.argv[1], sys.argv[2]
hist = json.load(sys.stdin)
if len(hist.get("ops", [])) >= hist.get("size", 0) > 0:
    print("osd.%s: the op history is full: it has dropped its shortest ops" % osd,
          file=sys.stderr)
for op in hist.get("ops", []):
    d = op.get("description", "")
    m = re.search(r":(" + re.escape(prefix) + r"[^: ]*):\S* (\[.*\]) snapc .* ([a-z_+?]+) e\d+", d)
    if m:
        ev = [e.get("event") for e in op.get("type_data", {}).get("events", [])]
        print(osd, m.group(1), m.group(3), m.group(2).replace(" ", "_"),
              "served" if "started" in ev else "bounced")
' "$osd" "$prefix"
    done
}

# kvt_osd_down <id> / kvt_osd_up <id>: down in the map and kept down, and
# back.  The daemon keeps running; clients see the same maps as for a
# stopped OSD.
kvt_osd_down() {
    # an OSD marked down too often in a short time gives up and exits
    ceph tell "osd.$1" injectargs --osd_max_markdown_count=1000 > /dev/null 2>&1 || true
    ceph osd set-group noup "osd.$1" > /dev/null
    ceph osd down "$1" > /dev/null
}

kvt_osd_up() {
    local t=${2:-120} end
    ceph osd unset-group noup "osd.$1" > /dev/null
    end=$(( $(date +%s) + t ))
    until ceph osd dump | grep -qE "^osd\.$1 up "; do
        [ "$(date +%s)" -lt "$end" ] || { kvt_log "osd.$1 not up after ${t}s"; return 1; }
        sleep 2
    done
}

# kvt_osd_cut <id> / kvt_osd_mend <id>: drop this node's packets to the OSD
# while the map still says it is up.  The guests' traffic leaves through
# this node, so they lose the OSD; the cluster does not.
_kvt_osd_addrs() {
    ceph osd dump -f json | python3 -c '
import json, sys
osd = int(sys.argv[1])
for o in json.load(sys.stdin)["osds"]:
    if o["osd"] == osd:
        for a in o["public_addrs"]["addrvec"]:
            ip, port = a["addr"].rsplit(":", 1)
            print(ip.strip("[]"), port)' "$1"
}

KVT_CUTS=
kvt_osd_cut() {
    local ip port
    while read -r ip port; do
        sudo iptables -I OUTPUT -p tcp -d "$ip" --dport "$port" -j DROP ||
            kvt_die "cannot add a packet filter rule (iptables)"
        KVT_CUTS="$KVT_CUTS $ip:$port"
    done < <(_kvt_osd_addrs "$1")
}

kvt_osd_mend() {
    local ip port
    while read -r ip port; do
        sudo iptables -D OUTPUT -p tcp -d "$ip" --dport "$port" -j DROP 2>/dev/null || true
    done < <(_kvt_osd_addrs "$1")
}

# kvt_osd_mend_all: every cut this test made, whatever the OSDs' addresses
# are now.  For a test's cleanup.
kvt_osd_mend_all() {
    local a
    for a in $KVT_CUTS; do
        sudo iptables -D OUTPUT -p tcp -d "${a%:*}" --dport "${a##*:}" -j DROP 2>/dev/null || true
    done
    KVT_CUTS=
}

# The replicated pool that holds image headers.
kvt_rbd_pool() {
    ceph osd pool ls | grep -qx rbd && return 0
    ceph osd pool create rbd 8 8 replicated --autoscale-mode=off > /dev/null
    rbd pool init rbd
}

# kvt_fs: the name of the file system the tests use (KVT_FS, or the first).
kvt_fs() {
    [ -n "${KVT_FS:-}" ] && { echo "$KVT_FS"; return 0; }
    ceph fs ls -f json | python3 -c '
import json, sys
fs = json.load(sys.stdin)
if not fs:
    sys.exit(1)
print(fs[0]["name"])' || kvt_die "no CephFS file system in this cluster"
}

# kvt_fs_ec_pool <pool> <k> <m> [stripe_unit]: an optimized EC pool added to
# the file system as a data pool.  A guest puts a directory on it with
#   setfattr -n ceph.dir.layout.pool -v <pool> /mnt/<dir>
kvt_fs_ec_pool() {
    kvt_ec_pool "$1" "$2" "$3" "${4:-4096}" cephfs
    ceph fs add_data_pool "$(kvt_fs)" "$1" > /dev/null
}

kvt_fs_pool_rm() {
    ceph fs rm_data_pool "$(kvt_fs)" "$1" > /dev/null 2>&1 || true
    kvt_pool_rm "$1"
}

# kvt_fail <text>: a failed check; the test goes on and ends with kvt_end.
KVT_FAILED=0
kvt_fail() {
    echo "FAIL: $*"
    KVT_FAILED=1
}

# An OSD that was up when the test began and is down at its end died during
# it: the guest can be content while an OSD aborted on what its kernel sent.
kvt_end() {
    local i
    if [ -n "${KVT_OSDS_UP:-}" ]; then
        for i in $(seq 30); do
            [ "$(kvt_up_osds)" -ge "$KVT_OSDS_UP" ] && break
            sleep 2
        done
        [ "$(kvt_up_osds)" -ge "$KVT_OSDS_UP" ] ||
            kvt_fail "down at the end, of $KVT_OSDS_UP OSDs up at the start: $(kvt_down_osds)"
    fi
    if [ "$KVT_FAILED" = 0 ]; then
        echo "OK: $(basename "$0")"
    else
        echo "FAILED: $(basename "$0")"
    fi
    return "$KVT_FAILED"
}
