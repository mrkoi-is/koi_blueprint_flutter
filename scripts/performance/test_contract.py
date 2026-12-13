"""可移植规则样本。合成数据仅用于验证判定器。"""

import hashlib
import unittest
from pathlib import Path

from gate import read
from gate import score as assess
from test_gate import sample


class ContractTest(unittest.TestCase):
    def test_portable(self):
        path = Path(__file__).with_name("contract.json")
        self.assertEqual(
            hashlib.sha256(path.read_bytes().replace(b"\r\n", b"\n")).hexdigest(),
            "4bf03e0b3a060b5e06c75e7019920ff18bf3d0e4f43795907d6725b8aaba7987",
        )
        suite = read(path)
        self.assertEqual(suite["schema"], 1)
        for case, old, new, expected in suite["cases"]:
            with self.subTest(case=case):
                result = assess(sample("v2", new), sample("v1", old) if old is not None else None)
                self.assertEqual(result["status"], expected)
                self.assertEqual(set(result["condition"]), set(suite["dimensions"]))
