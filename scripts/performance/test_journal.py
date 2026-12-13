"""跨进程本地明细的冲突、故障及容量边界。"""

import sqlite3
import tempfile
from contextlib import closing
from pathlib import Path
from unittest import TestCase, mock

import journal


class JournalTest(TestCase):
    def test_commit_replay_conflict_and_limit(self):
        with tempfile.TemporaryDirectory() as d, mock.patch.object(journal, "LIMIT", 3):
            keys = (Path(d) / "history.sqlite", "web", "search", "v1")
            event = dict(
                schema=1, id="trace", span="a", action="search", outcome="ok", durationMs=1, atMs=10
            )
            self.assertEqual(journal.append(*keys, [event])["inserted"], 1)
            self.assertEqual(journal.append(*keys, [event])["inserted"], 0)
            with self.assertRaises(ValueError):
                journal.append(*keys, [dict(event, span="b"), dict(event, durationMs=2)])
            self.assertEqual(journal.timeline(*keys)["events"], [event])
            with closing(sqlite3.connect(keys[0])) as lock:
                lock.execute("BEGIN EXCLUSIVE")
                with self.assertRaises(sqlite3.OperationalError):
                    journal.append(*keys, [event])
                lock.rollback()
            self.assertEqual(
                journal.append(*keys, [dict(event, span=k) for k in "bcd"])["evicted"], 1
            )
            self.assertEqual([r["span"] for r in journal.timeline(*keys)["events"]], list("bcd"))
            self.assertEqual(journal.timeline(*keys, trace="other")["observed"], 0)
            with self.assertRaises(ValueError):
                journal.append(*keys, [event] * 17)
            with self.assertRaises(ValueError):
                journal.append(*keys, [dict(event, extra="a" * 3000)])

    def test_full_disk_preserves_committed_rows(self):
        with tempfile.TemporaryDirectory() as d:
            keys = (Path(d) / "history.sqlite", "server", "search", "v1")
            event = dict(
                schema=1, id="trace", span="a", action="search", outcome="ok", durationMs=1, atMs=10
            )
            journal.append(*keys, [event])
            connect = sqlite3.connect

            def full(*args, **kwargs):
                db = connect(*args, **kwargs)
                pages = db.execute("PRAGMA page_count").fetchone()[0]
                db.execute("PRAGMA max_page_count=" + str(pages))
                return db

            with (
                mock.patch.object(sqlite3, "connect", full),
                self.assertRaises(sqlite3.OperationalError) as thrown,
            ):
                journal.append(
                    *keys, [dict(event, span=str(i), extra="a" * 1300) for i in range(16)]
                )
            self.assertEqual(thrown.exception.sqlite_errorcode, sqlite3.SQLITE_FULL)
            self.assertEqual(journal.timeline(*keys)["events"], [event])
