#!/usr/bin/env python3
# python3 -m unittest -v test_chaos (from this directory)
import os
import sys
import unittest

os.environ.setdefault("CEPH_BUILD", "/nonexistent")
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import chaos  # noqa: E402


class WorkloadNames(unittest.TestCase):
    def test_names_match_whole(self):
        w = chaos.parse_workloads("ioseqsdrec,radossd")
        self.assertEqual(w, {"ioseqsdrec", "radossd"})
        self.assertNotIn("ioseq", w)
        self.assertNotIn("ioseqsd", w)
        self.assertNotIn("rados", w)

    def test_unknown_name_refused(self):
        with self.assertRaises(SystemExit):
            chaos.parse_workloads("rados,iosqe")


class InjectionBudget(unittest.TestCase):
    def test_no_injecting_workload(self):
        self.assertEqual(chaos.injection_budget(True, 1, 1, {"rados", "ioseqsd"}), 1)
        self.assertEqual(chaos.injection_budget(False, 0, 1, {"rados"}), 1)

    def test_ec_m1_refused(self):
        # k=2 m=1: the injected read error and one OSD out leave one shard
        with self.assertRaises(SystemExit):
            chaos.injection_budget(True, 1, 1, {"ioseqsdrec"})

    def test_replicated_refused(self):
        with self.assertRaises(SystemExit):
            chaos.injection_budget(False, 0, 1, {"ioseqrec"})

    def test_ec_keeps_one_shard(self):
        self.assertEqual(chaos.injection_budget(True, 2, 2, {"ioseqrec"}), 1)
        self.assertEqual(chaos.injection_budget(True, 3, 3, {"ioseqsdrec", "rados"}), 2)


class DeepScrubAll(unittest.TestCase):
    # PG 2.0 ignores the first request, as an OSD that drops it does
    def setUp(self):
        self.now = 0.0
        self.asked = []
        self.stamps = {"1.0": "a", "2.0": "a"}
        self.findings = []
        self.fatals = []
        c = chaos.Chaos.__new__(chaos.Chaos)
        c.args = type("Args", (), {"clean_timeout": 2400})()
        c.cluster = type("Cluster", (), {"all_pgs": lambda _: [
            {"pgid": k, "last_deep_scrub_stamp": v} for k, v in self.stamps.items()]})()
        c.check = lambda: True
        c.finding = self.findings.append
        c.fatal = self.fatals.append
        self.c = c
        self.saved = (chaos.ceph, chaos.time.time, chaos.time.sleep)
        chaos.ceph = self.ceph
        chaos.time.time = lambda: self.now
        chaos.time.sleep = self.sleep

    def tearDown(self):
        chaos.ceph, chaos.time.time, chaos.time.sleep = self.saved

    def ceph(self, cmd, timeout=90, quiet=False):
        pgid = cmd.split()[-1]
        self.asked.append(pgid)
        if pgid == "1.0" or self.asked.count("2.0") > 1:
            self.stamps[pgid] = "b"

    def sleep(self, secs):
        self.now += secs

    def test_dropped_request_asked_again(self):
        self.assertTrue(self.c.deep_scrub_all())
        self.assertEqual(self.asked, ["1.0", "2.0", "2.0"])
        self.assertEqual(len(self.findings), 1)
        self.assertIn("2.0", self.findings[0])
        self.assertEqual(self.fatals, [])
        self.assertLess(self.now, 400)

    def test_timeout_when_never_scrubbed(self):
        self.ceph = lambda cmd, timeout=90, quiet=False: self.asked.append(cmd)
        chaos.ceph = self.ceph
        self.assertFalse(self.c.deep_scrub_all())
        self.assertEqual(len(self.fatals), 1)
        self.assertIn("DEEP_SCRUB_TIMEOUT", self.fatals[0])


if __name__ == "__main__":
    unittest.main()
