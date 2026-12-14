"""只验证分卷、完整性和判分，不代表任何实际 Skill 的评测结论。"""

import unittest

from blind import ARMS, METRICS, assess_blind, shuffle


class BlindTest(unittest.TestCase):
    def test_design(self):
        runs = {
            arm: [
                dict(case="a", repeat=n, context="env1", text="reply") for n in (1, 2)
            ]
            for arm in ARMS
        }
        papers, key = shuffle(runs)
        self.assertTrue(all(set(p) == {"id", "case", "text"} for p in papers))
        scores = [
            dict(
                id=p["id"],
                severe=False,
                reviewer="independent",
                evidence="unit-test",
                **dict.fromkeys(METRICS, 1),
            )
            for p in papers
        ]
        self.assertEqual(assess_blind(key, papers, scores)["status"], "PASS")
        selected = next(r for r in scores if key["labels"][r["id"]][0] == "candidate")
        selected["severe"] = True
        self.assertEqual(assess_blind(key, papers, scores)["status"], "FAIL")
        selected["severe"] = False
        selected["recall"] = 0
        self.assertEqual(assess_blind(key, papers, scores)["declined"], ["recall"])
        with self.assertRaises(ValueError):
            assess_blind(key, papers, scores[:-1])
        with self.assertRaises(ValueError):
            assess_blind(key, papers[:-1], scores)
        runs["control"].pop()
        with self.assertRaises(ValueError):
            shuffle(runs)


class BlindEvidenceTest(unittest.TestCase):
    def setUp(self):
        from gate import digest

        self.runs = {
            a: [
                dict(
                    case="retry",
                    repeat=n,
                    text=f"{a}-{n}",
                    context="lab",
                    author="writer",
                    model="fixed",
                    tools="tools",
                    budget="limit",
                    tokens=8,
                    elapsedMs=12,
                    cost=0,
                )
                for n in (1, 2)
            ]
            for a in ARMS
        }
        self.papers, self.key = shuffle(self.runs)
        self.seal = digest(self.key)
        self.reviews = [
            dict(
                id=p["id"],
                reviewer="outside",
                evidence="verified",
                severe=False,
                **dict.fromkeys(METRICS, 1),
            )
            for p in self.papers
        ]

    def verify(self):
        from blind import verify_review

        return verify_review(self.key, self.papers, self.reviews, self.runs, self.seal)

    def test_sealed_costs_and_tampered_arm(self):
        self.assertEqual(self.verify()["costs"]["candidate"]["tokens"], 16)
        labels = self.key["labels"]
        a, b = next(iter(labels)), next(reversed(labels))
        labels[a], labels[b] = labels[b], labels[a]
        with self.assertRaises(ValueError):
            self.verify()

    def test_modified_source_without_reseal(self):
        self.runs["current"][0]["text"] = "rewritten"
        with self.assertRaises(ValueError):
            self.verify()

    def test_opposite_repeat_results_require_review(self):
        for row in self.reviews:
            arm, _, repeat = self.key["labels"][row["id"]]
            row["precision"] = int(repeat == (1 if arm == "candidate" else 2))
        result = self.verify()
        self.assertEqual(result["status"], "BLOCKED")
        self.assertFalse(result["declined"])
        self.assertEqual(
            result["reviewByRepeat"],
            [dict(case="retry", repeat=2, metrics=["precision"])],
        )
        # 已确认严重误判仍然优先失败。
        for row in self.reviews:
            if self.key["labels"][row["id"]][0] == "candidate":
                row["severe"] = True
                break
        self.assertEqual(self.verify()["status"], "FAIL")

    def test_author_cannot_score(self):
        self.reviews[0]["reviewer"] = "writer"
        with self.assertRaises(ValueError):
            self.verify()

    def test_budget_and_invalid_cost(self):
        from blind import evidence

        row = self.runs["candidate"][0]
        for field, value in (
            ("budget", "other"),
            ("model", "different"),
            ("tools", "new"),
            ("tokens", True),
            ("elapsedMs", 0),
            ("cost", float("nan")),
        ):
            old = row[field]
            row[field] = value
            with self.assertRaises(ValueError):
                evidence(self.runs)
            row[field] = old
