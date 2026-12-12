=====================================
Kernel client tests in a QEMU guest
=====================================

These workunits test a kernel client (libceph, rbd, CephFS) that is not the
kernel of the node they run on.  They build the kernel under test from a
git commit, boot it under QEMU on the client node and run commands in the
guest against the cluster that the job set up.  A branch of ceph-client can
so be tested before any package of it exists.

A test has two sides.  The host side is the workunit: it sets up pools and
images with the ``ceph`` and ``rbd`` commands, starts guests, changes the
cluster while they run and looks at what the OSDs saw.  The guest side is a
command file under ``guest/``: it maps images or mounts CephFS with the
kernel under test and checks data.

A run fails when the guest's commands fail, when the guest does not finish
in time, or when its kernel logs a warning, a BUG, or a KASAN, lockdep or
similar report.

The tests of EC direct reads and of pool migration need a kernel and a Ceph
that have them; on a kernel without the feature a test says so and fails.
The node's own kernel is not used: schedule the suite with ``-k none``.

Requirements
============

On the client node: an x86_64 machine, QEMU (``qemu-kvm`` or
``qemu-system-x86``), what a kernel build needs (gcc, make, flex, bison, bc,
libelf and openssl headers), cpio, python3, and the ``ceph`` and ``rbd``
commands with the admin keyring.  KVM is used when ``/dev/kvm`` is
writable; without it the guest runs under TCG, several times slower.

The guest's userspace is this node's bash and tools, copied into an
initramfs with their libraries.  libceph, rbd and CephFS are built into the
kernel, so the initramfs holds no modules.  The guest reaches the cluster
through QEMU's user-mode networking; nothing on the node's network changes.

Settings
========

Environment variables, set under ``workunit: env:`` in a suite:

``KVT_KERNEL_REPO``, ``KVT_KERNEL_REF``
    The kernel under test: a branch, a tag or a commit (its full id) of a
    repository.  Default: ``testing`` of
    https://github.com/ceph/ceph-client.git.  It is fetched once per job.
``KVT_KERNEL_SRC``
    A kernel tree on the node, used as it is in place of a fetch.
``KVT_SLOT``
    Set by a test before it fetches a second kernel (one without a fix, to
    show that the test fails there): the second kernel gets a source tree
    of its own beside the first.  See ``t_fs_sparse_cancel.sh``.
``KVT_FLAVOUR``
    ``debug`` (default) adds ``debug.config``: KASAN, lock and object
    debugging.  ``plain`` leaves it out.
``KVT_CONFIG_EXTRA``
    More config fragments (paths).
``KVT_MEM``, ``KVT_SMP``, ``KVT_TIMEOUT``
    Guest memory in MiB (2048), CPUs (2), and seconds before a guest is
    stopped (900).
``KVT_LOGLEVEL``
    The guest console's log level (5: warnings and worse, which is what
    fails a run; 7 adds libceph's own messages).
``KVT_JOBS``
    Parallel jobs of the kernel build (all CPUs).
``KVT_CACHE``, ``KVT_OUT``
    Where the kernel tree and builds are kept (``/var/tmp/kernel-vm``;
    ``cleanup.sh`` removes it) and where each guest's console goes
    (``$TESTDIR/archive/kernel-vm``, which teuthology archives).

Running by hand
===============

With ``ceph`` and ``rbd`` working against a cluster whose monitors and OSDs
listen on an address other than 127.0.0.1::

    KVT_KERNEL_SRC=~/linux KVT_CACHE=/var/tmp/kvt ./selftest.sh
    KVT_KERNEL_SRC=~/linux KVT_CACHE=/var/tmp/kvt ./t_ec_direct_read.sh

Writing a test
==============

The host side sources ``lib.sh`` and calls ``kvt_setup``.  Then:

``kvt_vm_run <vm> <command file>... [VAR=value...]``
    Boot a guest, run the command files in it, return their status.
``kvt_vm_start``, ``kvt_vm_wait``
    The same in two steps, for a host that works while the guest runs.
``kvt_vm_wait_mark <vm> <regex> [seconds]``
    Wait for a line on the guest's console; the guest writes them with
    ``kc_mark``.
``kvt_vm_send <vm> <line>``
    A line for the guest, which reads it with ``kc_wait_host``.
``kvt_vm_kill <vm>``, ``kvt_vm_kill_all``
    Stop a guest under its feet, as a client that dies; and every guest
    that still runs, which a test's cleanup does first.
``kvt_osd_ops <object prefix>``
    The ops on those objects that each OSD remembers, with their flags and
    whether the OSD started on them.  This is how a test shows that a read
    was direct (``ec_direct_read``), which OSD got it, and that the shard
    served it.
``kvt_settle <pool>``, ``kvt_settle_start <pool>``, ``kvt_settle_stop``
    Write filler to every PG of a pool.  A shard of an optimized EC pool
    serves reads of an object only after the next write to its PG; before
    that it bounces them and the client reads through the primary.  A test
    that wants direct reads served settles the pool between its writes and
    its reads.
``kvt_osd_down``, ``kvt_osd_up``, ``kvt_osd_cut``, ``kvt_osd_mend``
    An OSD down in the map, and an OSD that the guests cannot reach while
    the map says it is up.

In the guest: ``kc_rbd_map``, ``kc_rbd_unmap``, ``kc_mount``, ``kc_mark``,
``kc_wait_host``, ``kc_osdc``, ``kc_dmesg`` (``guest/lib.sh``).
