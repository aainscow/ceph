#!/usr/bin/env python3
"""Write (create or overwrite) or remove COUNT objects PREFIX00000000...
with up to INFLIGHT librados aio ops in flight, and print the rate.

usage: fill.py POOL write|remove --count N [--size B] [--prefix P]
               [--inflight N] [--seed S]
"""

import argparse
import os
import random
import sys
import threading
import time

import rados


def main():
    p = argparse.ArgumentParser()
    p.add_argument("pool")
    p.add_argument("op", choices=["write", "remove"])
    p.add_argument("--count", type=int, required=True)
    p.add_argument("--size", type=int, default=4096)
    p.add_argument("--prefix", default="obj")
    p.add_argument("--inflight", type=int, default=64)
    p.add_argument("--seed", type=int, default=1)
    a = p.parse_args()

    cluster = rados.Rados(conffile=os.environ.get("CEPH_CONF", ""))
    cluster.connect()
    ioctx = cluster.open_ioctx(a.pool)
    data = random.Random(a.seed).randbytes(a.size)
    slots = threading.Semaphore(a.inflight)
    errors = []

    def done(completion):
        r = completion.get_return_value()
        if r < 0 and not (a.op == "remove" and r == -2):
            errors.append(r)
        slots.release()

    start = time.time()
    for i in range(a.count):
        slots.acquire()
        name = f"{a.prefix}{i:08d}"
        if a.op == "write":
            ioctx.aio_write_full(name, data, oncomplete=done)
        else:
            ioctx.aio_remove(name, oncomplete=done)
    for _ in range(a.inflight):
        slots.acquire()
    seconds = time.time() - start
    ioctx.close()
    cluster.shutdown()
    print(f"{a.op} pool={a.pool} count={a.count} seconds={seconds:.1f} "
          f"ops_per_s={a.count / seconds:.0f} errors={len(errors)}")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
