"""两版平台事件复算、持久历史和人工审批的本地夹具。"""

import json
import tempfile
import unittest
from pathlib import Path

from gate import digest, read, register
from records import aggregate, evaluate, extract, workload
from test_gate import sample
from upgrade_gate import combined


def fixture(version="v1", ms=80):
    head = sample(version)
    head.pop("rounds")
    head.update(platform="chromium", device="testmachine", concurrency=2)
    runs = []
    for i in range(3):
        events = [
            dict(
                id=f"{version}-{i}-{j}",
                startMs=j * 50,
                endMs=j * 50 + ms,
                outcome="ok",
                correct=True,
            )
            for j in range(20)
        ]
        runs.append(
            dict(
                id=str(i),
                planned=20,
                events=events,
                complete=True,
                resources=dict(cpuPct=10, rssMiB=32, writeBytes=25, networkBytes=40),
            )
        )
    return dict(schema=2, kind="platform.events", captureId=version, conditions=head, runs=runs)


class EvidenceTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.registry = self.root / "registry.json"
        self.old, self.oldproof = self.emit(fixture())
        base = read(self.old)
        self.row = dict(
            origin="new",
            stableId="search",
            ruleDigest=digest(base["rule"]),
            workloadDigest=workload(base),
        )
        self.registry.write_text(
            json.dumps({"scenarios": {"search": self.row, "lookup": self.row}})
        )

    def test_previous_migration_is_a_second_mandatory_comparison(self):
        historic = self.initial()
        current, proof = self.emit(fixture("v3", 80))
        original = fixture("v2", 70)
        self.emit(original)
        raw = self.root / "v2.events.json"
        def compare():
            return combined(current, proof, self.registry, historic, raw, digest(original))
        answer = compare()
        self.assertEqual(answer["history"]["status"], "PASS")
        self.assertEqual(answer["before"]["status"], "FAIL")
        self.assertEqual(answer["status"], "FAIL")
        original = fixture("v2", 80)
        raw.write_text(json.dumps(original))
        self.assertEqual(compare()["status"], "PASS")
        raw.write_text("{}")
        self.assertEqual(compare()["status"], "BLOCKED")

    def emit(self, raw):
        name = raw["captureId"]
        path = self.root / (name + ".events.json")
        path.write_text(json.dumps(raw))
        files = extract(path, self.root / (name + ".json"))
        return Path(files["current"]), Path(files["proof"])

    def initial(self):
        answer = evaluate(self.old, None, self.oldproof, self.registry, self.root)
        self.assertEqual(answer["status"], "INITIAL")
        self.assertEqual(answer["regression"], "NOT_APPLICABLE")
        return Path(answer["entry"])

    def test_lifecycle(self):
        ref = self.initial()
        before = ref.read_bytes()
        data, proof = self.emit(fixture("v2"))
        self.assertEqual(evaluate(data, ref, proof, self.registry)["status"], "PASS")
        self.assertEqual(evaluate(data, None, proof, self.registry, self.root)["status"], "BLOCKED")
        with self.assertRaises(ValueError):
            register(read(data), self.registry, self.root, proof=proof)
        alias = fixture("v3")
        alias["conditions"]["scenario"] = "lookup"
        changed, meta = self.emit(alias)
        self.assertEqual(evaluate(changed, ref, meta, self.registry)["status"], "PASS")
        with self.assertRaises(ValueError):
            register(read(changed), self.registry, self.root / "lost", proof=meta)
        approval = dict(
            stableId="search",
            fingerprint=digest(read(data)),
            approvedBy="owner",
            approvedAt="2026-12-12",
            reason="设备替换",
        )
        with self.assertRaises(ValueError):
            register(read(changed), self.registry, self.root, approval, proof=meta)
        entry = register(read(data), self.registry, self.root, approval, proof=proof)
        self.assertEqual(entry["status"], "REBUILT")
        self.assertEqual(before, ref.read_bytes())
        with self.assertRaises(ValueError):
            evaluate(changed, ref, meta, self.registry)

    def test_proof_and_rules(self):
        ref = self.initial()
        current, proof = self.emit(fixture("v2", 100))
        self.assertEqual(evaluate(current, ref, proof, self.registry)["status"], "FAIL")
        with self.assertRaises(ValueError):
            evaluate(current, self.old, proof, self.registry)
        bad = fixture("v3")
        bad["conditions"]["rule"]["regressionPct"] = 400
        other, meta = self.emit(bad)
        with self.assertRaises(ValueError):
            evaluate(other, ref, meta, self.registry)
        report = read(current)
        report["rounds"][0]["timesMs"][0] = 1
        current.write_text(json.dumps(report))
        evidence = read(proof)
        evidence["sampleDigest"] = digest(report)
        proof.write_text(json.dumps(evidence))
        with self.assertRaises(ValueError):
            evaluate(current, ref, proof, self.registry)
        (self.root / "v2.events.json").write_text("unrelated")
        with self.assertRaises(ValueError):
            evaluate(current, ref, proof, self.registry)

    def test_bad_events(self):
        bad = fixture()
        bad["runs"][0]["events"][1]["id"] = bad["runs"][0]["events"][0]["id"]
        with self.assertRaises(ValueError):
            aggregate(bad)
        ref = self.initial()
        bad = fixture("v2")
        bad["runs"][0]["resources"]["rssMiB"] = 450
        data, proof = self.emit(bad)
        self.assertEqual(evaluate(data, ref, proof, self.registry)["status"], "FAIL")
        bad = fixture("v3")
        bad["conditions"]["cold"] = False
        data, proof = self.emit(bad)
        with self.assertRaises(ValueError):
            evaluate(data, ref, proof, self.registry)

    def test_unstable_not_established(self):
        bad = fixture("v2")
        for i, run in enumerate(bad["runs"]):
            for event in run["events"][-2:]:
                event["endMs"] += 55 * i
        data, proof = self.emit(bad)
        self.assertEqual(evaluate(data, None, proof, self.registry, self.root)["status"], "BLOCKED")
        self.assertFalse((self.root / "search").exists())
        self.assertEqual(read(self.registry)["scenarios"]["search"]["origin"], "new")

    def test_relabelled_capture_and_partial_replay_are_blocked(self):
        old = self.initial()
        for n in (1, 3):
            replay = fixture("v" + str(n + 2))
            replay["runs"][:n] = fixture()["runs"][:n]
            replay["runs"][0]["events"][0]["annotation"] = "different metadata"
            data, proof = self.emit(replay)
            with self.subTest(n=n), self.assertRaisesRegex(ValueError, "复用"):
                evaluate(data, old, proof, self.registry)
