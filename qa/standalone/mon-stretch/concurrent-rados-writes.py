#!/usr/bin/env python3

import argparse
import time

import rados


def parse_args():
    parser = argparse.ArgumentParser(
        description="Submit two RADOS AIO writes concurrently")
    parser.add_argument("--pool", required=True)
    parser.add_argument("--oid1", required=True)
    parser.add_argument("--offset1", required=True, type=int)
    parser.add_argument("--file1", required=True)
    parser.add_argument("--oid2", required=True)
    parser.add_argument("--offset2", required=True, type=int)
    parser.add_argument("--file2", required=True)
    parser.add_argument("--log", required=True)
    return parser.parse_args()


def main():
    args = parse_args()

    cluster = rados.Rados(conffile="/dev/null")
    cluster.connect()
    ioctx = cluster.open_ioctx(args.pool)
    try:
        with open(args.file1, "rb") as input_file:
            data1 = input_file.read()
        with open(args.file2, "rb") as input_file:
            data2 = input_file.read()

        submitted = time.time_ns()
        completion1 = ioctx.aio_write(
            args.oid1, data1, offset=args.offset1)
        completion2 = ioctx.aio_write(
            args.oid2, data2, offset=args.offset2)

        with open(args.log, "a", encoding="utf-8") as output:
            output.write(
                f"{submitted} submit oid={args.oid1} "
                f"offset={args.offset1} len={len(data1)}\n"
                f"{time.time_ns()} submit oid={args.oid2} "
                f"offset={args.offset2} len={len(data2)}\n")

        completion1.wait_for_complete_and_cb()
        completion1_result = completion1.get_return_value()
        completion1_done = time.time_ns()
        completion2.wait_for_complete_and_cb()
        completion2_result = completion2.get_return_value()
        completion2_done = time.time_ns()

        with open(args.log, "a", encoding="utf-8") as output:
            output.write(
                f"{completion1_done} complete oid={args.oid1} "
                f"result={completion1_result}\n"
                f"{completion2_done} complete oid={args.oid2} "
                f"result={completion2_result}\n")

        if completion1_result != 0 or completion2_result != 0:
            raise RuntimeError(
                "concurrent writes failed: "
                f"{args.oid1}={completion1_result}, "
                f"{args.oid2}={completion2_result}")
    finally:
        ioctx.close()
        cluster.shutdown()


if __name__ == "__main__":
    main()
