"""复查曾错误放行的输入。"""

import hashlib
import json
import tempfile
import unittest
from pathlib import Path

from check import evaluate
from gate import assess, digest, measure
from test_gate import sample


class BoundaryTest(unittest.TestCase):
    def test_late_input(self):
        data = sample("v2")
        for row in data["rounds"]:
            row.update(deliveredOnTime=0, dispatchP95Ms=1500)
        self.assertEqual(assess(data, sample())["status"], "BLOCKED")

    def test_different_environment(self):
        for field, value in (("cold", False), ("concurrency", 7), ("rate", 80)):
            data = sample("v2")
            data[field] = value
            self.assertEqual(assess(data, sample())["status"], "BLOCKED", field)

    def test_variable_tail(self):
        x = sample("v2")
        for i, r in enumerate(x["rounds"]):
            r["timesMs"][-2:] = [80 + 55 * i] * 2
        self.assertTrue(measure(x)["missing"])

    def test_tampered_rule(self):
        before, current = sample("old"), sample("new", 180)
        for data in (before, current):
            data["rule"]["regressionPct"] = 200
        self.assertEqual(assess(current, before)["status"], "BLOCKED")

    def test_unrelated_proof(self):
        with tempfile.TemporaryDirectory() as root:
            p = Path(root)
            data, old = sample("v2"), sample()
            data["platform"] = old["platform"] = "chromium"
            file = p / "raw"
            file.write_text('{"schema":1,"cases":[]}')
            proof = dict(
                schema=1,
                source="platform",
                rawFile="raw",
                rawSha256=hashlib.sha256(file.read_bytes()).hexdigest(),
                sampleDigest=digest(data),
                conditions={
                    k: data[k]
                    for k in ("version", "scenario", "device", "platform", "build", "dataset")
                },
            )
            for name, obj in (("data", data), ("old", old), ("proof", proof)):
                (p / name).write_text(json.dumps(obj))
            with self.assertRaises(ValueError):
                evaluate(p / "data", p / "old", p / "proof")

    def test_round_environment_mismatch(self):
        from records import aggregate
        from test_records import fixture

        for key, value in (
            ("cold", False),
            ("concurrency", 3),
            ("rate", 40),
            ("device", "different"),
        ):
            raw = fixture()
            raw["runs"][1][key] = value
            with self.assertRaises(ValueError, msg=key):
                aggregate(raw)
        raw = fixture()
        raw["runs"][0]["conditions"] = {"cold": False}
        with self.assertRaises(ValueError):
            aggregate(raw)

    def test_blind_decline_cannot_be_offset(self):
        from blind import ARMS, METRICS, assess_blind, shuffle

        runs = {
            arm: [
                dict(case=c, repeat=n, context="env", text="ok")
                for c in ("core", "other")
                for n in (1, 2)
            ]
            for arm in ARMS
        }
        papers, key = shuffle(runs)
        rows = []
        for token, (arm, case, _) in key["labels"].items():
            scores = dict.fromkeys(METRICS, 1)
            scores["preservation"] = int((arm == "candidate") == (case == "other"))
            rows.append(dict(id=token, severe=False, reviewer="alice", evidence="test", **scores))
        self.assertEqual(assess_blind(key, papers, rows)["status"], "FAIL")
        self.assertEqual(
            assess_blind(key, papers, rows)["declinedByCase"], {"core": ["preservation"]}
        )
        key["labels"].pop(rows.pop()["id"])
        with self.assertRaises(ValueError):
            assess_blind(key, papers, rows)

    def test_backend_export_failures_are_visible(self):
        from diagnose import inspect

        base = dict(schema=1, details=[], groups=[], counters={}, total=8)
        backend = dict(base, dropped=3, exportDropped=2, exportFailures=7)
        browser = dict(base, failures=4, dropped=5)
        report = inspect([("backend", backend), ("browser", browser)])
        a, b = report["sources"]
        self.assertEqual((a["failures"], a["dropped"], a["exportDropped"]), (7, 3, 2))
        self.assertEqual((b["failures"], b["dropped"]), (4, 5))
        self.assertNotIn("exportDropped", b)
