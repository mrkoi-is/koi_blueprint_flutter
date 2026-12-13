"""只验证分卷、完整性和判分，不代表任何实际 Skill 的评测结论。"""

import unittest

from blind import ARMS, METRICS, assess_blind, shuffle


class BlindTest(unittest.TestCase):
    def test_design(self):
        runs = {
            arm: [dict(case="a", repeat=n, context="env1", text="reply") for n in (1, 2)]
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
