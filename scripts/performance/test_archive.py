import json
import sqlite3
import tempfile
import unittest
from pathlib import Path

from archive import CAPACITY, LIMIT, fetch, save
from diagnose import inspect


class ArchiveTest(unittest.TestCase):
    def test_storage(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            db = root / "perf.db"
            sample = root / "scene.json"
            row = dict(
                id="abc", span="d", action="scroll", outcome="ok", durationMs=5, atMs=3, schema=1
            )
            data = dict(
                total=1, counters={"scroll": {"total": 1}}, groups=[], details=[row], schema=1
            )
            sample.write_text(json.dumps(data))
            for i in range(CAPACITY + 1):
                status = save(db, sample, "scroll", str(i))
                self.assertEqual(status["evicted"], int(i == CAPACITY))
            self.assertEqual(save(db, sample, "scroll", "2")["evicted"], 0)
            self.assertEqual(fetch(db, "scroll", "2"), data)
            with self.assertRaises(ValueError):
                fetch(db, "scroll", "0")
            with self.assertRaises(sqlite3.Error):
                save(root, sample, "scroll", "1")
            self.assertEqual(len(inspect([("a", data), ("b", data)])["traces"]["abc"]), 2)
            data["recent"] = [row]
            self.assertEqual(len(inspect([("a", data)])["traces"]["abc"]), 1)
            row["schema"] = 0
            with self.assertRaises(ValueError):
                inspect([("a", data)])
            sample.write_text(json.dumps(data))
            with self.assertRaises(ValueError):
                save(db, sample, "scroll", "2")
            sample.write_bytes(b"x" * (LIMIT + 1))
            with self.assertRaises(ValueError):
                save(db, sample, "scroll", "2")
            self.assertEqual(fetch(db, "scroll", "2")["details"][0]["schema"], 1)

    def test_trace_coverage(self):
        row = dict(
            id="search",
            schema=1,
            span="first",
            parentSpan="missing",
            attempt=1,
            atMs=1,
            sampleReason="periodic",
        )
        next_event = {**row, "span": "second", "attempt": 2}
        left = dict(schema=1, details=[row, row, next_event], groups=[])
        right = dict(schema=1, details=[], groups=[])
        out = inspect([("app", left), ("server", right)])
        self.assertEqual(len(out["traces"]["search"]), 2)
        item = out["coverage"]["search"]
        self.assertEqual(item["attempts"], [1, 2])
        self.assertEqual(item["unobservedSources"], ["server"])
        self.assertEqual(item["unobservedParents"], ["missing"])
        self.assertNotIn("durationMs", item)
