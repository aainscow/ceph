#!/usr/bin/env bash
# A split read puts its bytes and zeros at the right place of every kind of
# buffer the kernel's readers hand it, and touches nothing outside the
# data; and each of its sub-reads carries the read's truncate_seq and
# truncate_size (KUnit ec_split_cursor_test, split_read_truncate_test).
#
# The guest (guest/fs-buffers.cmd) reads, with read_from_replica=balance:
#   krbd O_DIRECT 1536 bytes before an object boundary to three chunks past
#     it (a bio whose split part starts inside a bio_vec), into dd's buffer
#     and into a hugetlb buffer whose bio_vecs can span pages;
#   CephFS O_DIRECT into a buffer 1001 bytes into its page (bio_vecs);
#   CephFS buffered reads (netfs: an iterator over a folio queue);
#   CephFS buffered reads on a nopagecache mount (a page vector whose data
#     starts 712 bytes into its first page);
# the CephFS ones on an optimized EC 2+1 data pool with 16 KiB chunks over a
# file with 4 KiB holes inside chunks, on a plain and on a sparseread mount
# (where the holes reach the buffer as zeros the split read writes).  The
# reads into an anonymous or hugetlb mapping (a helper built here and handed
# to the guest: its python3 has no standard library) find 0xa5 left before
# and after the buffer.  Each read must match a model of the data, and the
# dynamic debug lines must show the split read that served it complete
# without going on to the primary; after the host flushes the MDS journal
# the guest writes filler to every PG, and a read that still went to the
# primary is read again after more filler, three times at most.
#
# Truncation: a file is written, cut to 40000 bytes and grown back, so its
# truncate_seq is 2.  Read with O_DIRECT under balance, then on a mount
# without it: the OSDs' op histories must show every sub-read (both data
# shards) as "read 4096~<len> [<seq>@40000]" with seq at least 2, and the
# same in the read the primary got whole (the OSD may show <len> already cut
# at the object's end).  That the shards then hide bytes past a truncation
# they have not applied is not tested: it needs the MDS's TRUNCATE held back
# at the primary alone.
set -e
. "$(dirname "$0")/lib.sh"
kvt_setup
kvt_need_direct_reads
kvt_keep_op_history

rp=kvt-fsb-rbd fp=kvt-fsb vm=fsbuf
fs=$(kvt_fs)
cleanup() {
    kvt_vm_kill_all
    rbd rm --no-progress rbd/kvt-fsb-img > /dev/null 2>&1 || true
    kvt_pool_rm $rp
    kvt_fs_pool_rm $fp
}
trap cleanup EXIT
cleanup

# helper_cmd: a command file that writes the guest's read helper to
# /tmp/kvt-bufio; its path on stdout.  Built here, as the guest has no
# compiler; it needs only the C library, which the guest has.
helper_cmd() {
    local d=$KVT_CACHE/fsbuf
    mkdir -p "$d"
    cat > "$d/kvt-bufio.c" <<'EOF'
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

/*
 * kvt-bufio <file> <offset> <length> <buffer offset> plain|huge direct|buffered <out>
 * One pread() into a buffer <buffer offset> bytes into an anonymous mapping
 * (huge: of 2 MiB hugetlb pages) filled with 0xa5.  Writes what was read to
 * <out> and prints "BUFIO read <n> before <changed> after <changed>", the
 * bytes of the mapping before and after the buffer that are not 0xa5 any
 * more.  Exits 0 if the read worked and none changed.
 */
int main(int argc, char **argv)
{
    size_t off, len, boff, map, i, before = 0, after = 0;
    int huge, fd, out;
    unsigned char *buf;
    ssize_t n;

    if (argc != 8) {
        fprintf(stderr, "usage: %s file offset length bufoff plain|huge direct|buffered out\n",
                argv[0]);
        return 2;
    }
    off = strtoull(argv[2], NULL, 0);
    len = strtoull(argv[3], NULL, 0);
    boff = strtoull(argv[4], NULL, 0);
    huge = !strcmp(argv[5], "huge");
    map = huge ? 2UL << 20 : 4096;
    map = (boff + len + 4096 + map - 1) / map * map;

    buf = mmap(NULL, map, PROT_READ | PROT_WRITE,
               MAP_PRIVATE | MAP_ANONYMOUS | (huge ? MAP_HUGETLB : 0), -1, 0);
    if (buf == MAP_FAILED) {
        printf("BUFIO mmap %zu bytes: %s\n", map, strerror(errno));
        return 2;
    }
    memset(buf, 0xa5, map);
    fd = open(argv[1], O_RDONLY | (strcmp(argv[6], "direct") ? 0 : O_DIRECT));
    if (fd < 0) {
        printf("BUFIO open %s: %s\n", argv[1], strerror(errno));
        return 2;
    }
    n = pread(fd, buf + boff, len, off);
    if (n < 0) {
        printf("BUFIO read: %s\n", strerror(errno));
        return 2;
    }
    for (i = 0; i < boff; i++)
        before += buf[i] != 0xa5;
    for (i = boff + len; i < map; i++)
        after += buf[i] != 0xa5;
    out = open(argv[7], O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (out < 0 || write(out, buf + boff, n) != n) {
        printf("BUFIO cannot write %s\n", argv[7]);
        return 2;
    }
    close(out);
    printf("BUFIO read %zd before %zu after %zu\n", n, before, after);
    return before || after;
}
EOF
    "${CC:-gcc}" -O2 -s -o "$d/kvt-bufio" "$d/kvt-bufio.c" > "$d/cc.log" 2>&1 ||
        { cat "$d/cc.log" >&2; kvt_die "cannot build the guest's read helper"; }
    {
        printf "printf '"
        od -An -v -tx1 "$d/kvt-bufio" | tr -d ' \n' | sed 's/../\\x&/g'
        printf "' > /tmp/kvt-bufio && chmod 755 /tmp/kvt-bufio\n"
    } > "$d/bufio.cmd"
    echo "$d/bufio.cmd"
}

# fsb_ops <object regex>: as srl_ops in t_split_read_layout.sh, "<osd>
# <client> <pgid> <object> <flags> <ops> served|bounced", blanks in <ops>
# as "_"
fsb_ops() {
    local osd
    for osd in $(ceph osd ls); do
        ceph tell "osd.$osd" dump_historic_ops 2>/dev/null |
        python3 -c '
import json, re, sys
osd, want = sys.argv[1], re.compile(sys.argv[2])
desc = re.compile(r"^osd_op\((client\.\d+)\.\d+:\d+ (\S+) (\S+) (\[.*\]) "
                  r"snapc \S+(?: RETRY=\d+)? (\S+) e\d+\)$")
for op in json.load(sys.stdin).get("ops", []):
    m = desc.match(op.get("description", ""))
    if not m:
        continue
    h = m.group(3).split(":")
    name = h[4] if len(h) > 5 else m.group(3)
    if not want.search(name):
        continue
    ev = [e.get("event") for e in op.get("type_data", {}).get("events", [])]
    print(osd, m.group(1), m.group(2), name, m.group(5),
          m.group(4).replace(" ", "_"), "served" if "started" in ev else "bounced")
' "$osd" "$1" || kvt_log "no op history from osd.$osd"
    done
}

kvt_rbd_pool
kvt_ec_pool $rp 2 1
kvt_image rbd kvt-fsb-img 2G $rp > /dev/null
kvt_fs_ec_pool $fp 2 1 16384
kvt_wait_clean
cmd=$(helper_cmd)

kvt_vm_start $vm "$cmd" fs-buffers.cmd SPEC=rbd/kvt-fsb-img POOL=$fp
kvt_vm_wait_mark $vm 'KVT-MARK FSB-WRITTEN' 900 ||
    { kvt_vm_wait $vm || true; echo "FAIL: the guest did not write its data"; exit 1; }
# The MDS writes a new file's backtrace to its first object when the journal
# segment is flushed: a write that the shards would not serve reads after.
ceph tell "mds.$fs:0" flush journal > /dev/null 2>&1 ||
    kvt_log "could not flush the journal of mds.$fs:0"
kvt_vm_send $vm go
kvt_vm_wait $vm || kvt_fail "the guest's reads (data, canaries, or what the split reads did)"
grep -aE '^FSB ' "$KVT_OUT/$vm/console" || true
ino=$(sed -n 's/.*KVT-MARK FSB-INO trunc \([0-9a-f]*\).*/\1/p' "$KVT_OUT/$vm/console" | head -1)
[ -n "$ino" ] || { echo "FAIL: no inode number from the guest"; exit 1; }

obj=$ino.00000000
ops=$KVT_OUT/$vm/osd-ops
fsb_ops "^$obj\$" > "$ops"
read -r -a act < <(ceph osd map $fp "$obj" -f json |
    python3 -c 'import json, sys; print(" ".join(str(o) for o in json.load(sys.stdin)["acting"]))')
python3 - "$ops" "${act[0]}" "${act[1]}" <<'EOF' || kvt_fail "the truncation the reads of $obj carried"
import re
import sys

ops, shard_osds = sys.argv[1], sys.argv[2:]
rd = re.compile(r"^\[read_4096~(\d+)(?:_\[(\d+)@(-?\d+)\])?"
                r"(,get-internal-versions-v2)?\]$")
subs, whole = [], []
for line in open(ops):
    osd, client, pgid, name, flags, op, ev = line.split()
    m = rd.match(op)
    if not m:
        continue
    t = (osd, m.group(1), m.group(2), m.group(3))
    if "ec_direct_read" in flags.split("+"):
        if m.group(4):
            subs.append(t)
    elif not m.group(4):
        whole.append(t)
print("truncate: sub-reads (osd len seq size): %s; read whole: %s" %
      ("; ".join(" ".join(map(str, s)) for s in subs),
       "; ".join(" ".join(map(str, w)) for w in whole)))
bad = []
for o in shard_osds:
    if not any(s[0] == o for s in subs):
        bad.append("no sub-read on osd.%s" % o)
if not whole:
    bad.append("no read of it whole")
for osd, length, seq, size in subs + whole:
    if seq is None or int(seq) < 2 or size != "40000":
        bad.append("osd.%s read 4096~%s carried truncation %s@%s, want 2 or more@40000" %
                   (osd, length, seq, size))
    if length not in ("49152", "35904"):
        bad.append("osd.%s read 4096~%s, not 49152 (or 35904, cut)" % (osd, length))
if len(set((s[2], s[3]) for s in subs + whole)) > 1:
    bad.append("the reads carried different truncations")
for b in bad:
    print("FAIL: truncate: " + b)
sys.exit(1 if bad else 0)
EOF

# the MDS purges the objects of deleted files; let it finish before the pool goes
t=0
while [ -n "$(rados -p $fp ls 2>/dev/null | head -1)" ] && [ $t -lt 120 ]; do
    sleep 2
    t=$((t + 2))
done

kvt_end
