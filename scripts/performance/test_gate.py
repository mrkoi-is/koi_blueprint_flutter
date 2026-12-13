"""按场景验证可比性和双重门槛。"""

import unittest

from gate import score as assess
from gate import select


def sample(version="v1", ms=80):
    data = dict(
        schema=1,
        scenario="search",
        version=version,
        revision="r1",
        device="fixture",
        dataset="small",
        network="offline",
        procedure="search_v1",
        platform="case",
        clock="monotonic",
        metric="result",
        build="profile",
        cold=True,
        concurrency=1,
        rate=20,
        rule=dict(
            maxMs=200,
            maxLatePct=0,
            resources=dict(cpuPct=90, rssMiB=128, writeBytes=1000, networkBytes=1000),
            minDeltaMs=2,
            regressionPct=10,
            noisePct=5,
        ),
    )
    data["rounds"] = [
        dict(
            id=str(i),
            sent=20,
            deliveredOnTime=20,
            planned=20,
            timesMs=[ms] * 20,
            failed=0,
            cancelled=0,
            pending=0,
            rejected=0,
            correct=True,
            withinBudget=True,
            complete=True,
        )
        for i in range(3)
    ]
    return data


class TestGate(unittest.TestCase):
    def test_two_limits(self):
        self.assertEqual(assess(sample("v2", 88), sample())["status"], "PASS")
        self.assertEqual(assess(sample("v2", 90), sample())["status"], "FAIL")
        self.assertEqual(assess(sample("v2", 201), sample("v1", 199))["status"], "FAIL")
        self.assertEqual(assess(sample("v2", 200), sample("v1", 199))["status"], "PASS")
        self.assertEqual(assess(sample("v2", 2), sample("v1", 1))["status"], "PASS")

    def test_incomplete(self):
        self.assertEqual(assess(sample())["status"], "BLOCKED")
        self.assertEqual(assess(sample(), sample())["status"], "BLOCKED")
        for key in (
            "build",
            "procedure",
            "dataset",
            "device",
            "platform",
            "network",
            "clock",
        ):
            current = sample("v2")
            current[key] = "different"
            self.assertEqual(assess(current, sample())["status"], "BLOCKED")
        for patch in (
            {"complete": False},
            {"sent": 19},
            {"timesMs": []},
            {"cancelled": 1},
        ):
            current = sample("v2")
            current["rounds"][0].update(patch)
            self.assertEqual(assess(current, sample())["status"], "BLOCKED")
        for patch in (
            {"failed": 1},
            {"rejected": 1},
            {"correct": False},
            {"withinBudget": False},
        ):
            current = sample("v2")
            current["rounds"][0].update(patch)
            self.assertEqual(assess(current, sample())["status"], "FAIL")

    def test_reject_invalid(self):
        for patch in ({"timesMs": [float("nan")]}, {"id": "1"}, {"failed": -1}):
            data = sample()
            data["rounds"][0].update(patch)
            with self.assertRaises(ValueError):
                assess(data)
        data = sample("v2")
        data["rounds"][0]["timesMs"] = [100] * 20
        self.assertEqual(assess(data, sample())["status"], "BLOCKED")

    def test_tail_and_cancellation(self):
        data = sample("v2")
        for row in data["rounds"]:
            row["timesMs"][-2:] = [120, 120]
        self.assertEqual(assess(data, sample())["status"], "FAIL")
        data = sample("v2")
        for row in data["rounds"]:
            row["cancelled"] = 1
            row["timesMs"].pop()
        self.assertEqual(assess(data)["missing"][0], "1 证据不完整或负载不一致")

    def test_risk(self):
        self.assertEqual(select(["README.md"]), ["daily"])
        self.assertEqual(select(["lib/features/list.dart"]), ["daily", "scenario"])
        for name in ("lib/core/a.dart", "package-lock.json", "unknown"):
            self.assertEqual(select([name])[-1], "architecture")


if __name__ == "__main__":
    unittest.main()
