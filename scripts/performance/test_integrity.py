"""重叠引用可以去重。相同身份的互相矛盾事件不能静默丢掉。"""

import unittest
from archive import validate
from diagnose import inspect
from gate import measure
from test_gate import sample


class Integrity(unittest.TestCase):
    def test_conflicting_span(self):
        row = dict(
            schema=1,
            action="scroll",
            id="trace",
            span="event",
            atMs=1,
            outcome="ok",
            durationMs=2,
        )
        report = dict(
            schema=1, details=[row], groups=[], recent=[dict(row, outcome="failed")]
        )
        with self.assertRaises(ValueError):
            inspect([("app", report)])

    def test_counters_cannot_cancel_out(self):
        for values in ((-1, 2), (True, 0)):
            with self.subTest(values=values):
                report = dict(
                    schema=1,
                    total=1,
                    details=[],
                    groups=[],
                    counters={"a": {"total": values[0]}, "b": {"total": values[1]}},
                )
                with self.assertRaises(ValueError):
                    validate(report)

    def test_cross_layer_unconfirmed_is_visible(self):
        report = dict(schema=1, details=[], groups=[], unconfirmed=5, trimmedDetails=2)
        source = inspect([("app", report)])["sources"][0]
        self.assertEqual(source.get("unconfirmed"), 5)
        self.assertEqual(source.get("trimmedDetails"), 2)

    def test_expected_cancellation_requires_integer_evidence(self):
        data = sample("candidate")
        data["expectedCancelled"] = False
        with self.assertRaises(ValueError):
            measure(data)
