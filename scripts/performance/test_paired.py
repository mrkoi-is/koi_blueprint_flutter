"""配对规则的合成反例，不得用于产品验收。"""
import unittest
from paired import SCENES, SOURCES, digest, limits, evaluate, writes


def fixture(scene):
    p = dict(device="test", application="demo", revision="abc", dataset="one", network="lab",
             procedure="trip", agent=True, scene=scene, hz=60, build="profile", work="fixed",
             artifacts=["off", "on"], prePairs=3, limits=limits(scene, 60))
    p["uncertainty"] = dict.fromkeys(p["limits"], 0)
    rows = []
    for i, switch in enumerate("00110001100110"):
        rows.append(dict(run=f"r{i}", on=switch == "1", artifact=p["artifacts"][int(switch)],
                         sources=dict.fromkeys(SOURCES, "meter"), work="fixed", lost=0, ms=1800000,
                         environment=digest(p), complete=True, writes=[], cpuMs=[3], rssBytes=[10000],
                         networkBytes=0, duplicates=0, connections=0, periodicWakes=0,
                         energyNwh=[500, 400], discharging=True, batteryPct=70, temperature=30,
                         startsMs=[[100, 110]] * 5, trips=30, expectedIds=[1, 2], drained=True,
                         frames=[[1, 3, 8], [2, 4, 7]]))
    return p, rows


class Paired(unittest.TestCase):
    def test_balanced(self):
        for scene in SCENES:
            plan, rows = fixture(scene)
            self.assertEqual(evaluate(plan, rows, digest(plan))["overhead"], "PASS")

    def test_exclusion(self):
        for state, patches in [
            ("BLOCKED", [dict(run="r1"), dict(lost=True), dict(lost=1), dict(work="different"),
                         dict(artifact="on"), dict(complete=False), dict(frames=[[1, 0, 2]]),
                         dict(frames=[[2, 0, 2], [1, 0, 2]]), dict(expectedIds=[1, 1]),
                         dict(energyNwh=[0, 0]), dict(cpuMs=[float("nan")]), dict(sources={})]),
            ("FAIL", [dict(duplicates=1), dict(connections=1), dict(periodicWakes=1),
                      dict(writes=[[999, 100000], [1001, 40000]])]),
        ]:
            for patch in patches:
                p, rows = fixture("paging")
                rows[-1].update(patch)
                self.assertEqual(evaluate(p, rows, digest(p))["overhead"], state, patch)

    def test_noise_and_overrun(self):
        p, rows = fixture("idle")
        rows[1]["energyNwh"] = [501, 400]
        rows[7]["energyNwh"] = [502, 400]
        self.assertEqual(evaluate(p, rows, digest(p))["overhead"], "BLOCKED")
        rows[7]["energyNwh"] = [504, 400]
        rows[12]["lost"] = 1
        self.assertEqual(evaluate(p, rows, digest(p))["overhead"], "FAIL")

    def test_registration(self):
        p, rows = fixture("cold")
        for invalid in [rows[1:], rows * 2]:
            with self.assertRaises(ValueError):
                evaluate(p, invalid, digest(p))
        p["limits"]["first"] = 30
        with self.assertRaises(ValueError):
            evaluate(p, rows, digest(p))

    def test_boundary(self):
        self.assertTrue(writes([[0, 131072], [1000, 114688], [60000, 131072]], False, 60000))
        self.assertFalse(writes([[0, 131072], [1000, 114689]], False, 60000))
        self.assertFalse(writes([[1, 1]], True, 60000))
