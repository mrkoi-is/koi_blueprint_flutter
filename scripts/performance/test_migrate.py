"""Isolated generated trees only. The real working tree is never a test fixture."""

import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from migrate import apply, index, preview, resume, rollback, seal


class TestUpgrade(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.old, self.new, self.app, self.store = [
            Path(temp.name).resolve() / k for k in ("old", "new", "project", "backup")
        ]
        for p in self.old, self.new, self.app:
            p.mkdir()
            (p / "config").write_text("original")
            (p / "keep").write_text("domain")
        (self.new / "config").write_text("changed")
        (self.app / "keep").write_text("business")
        (self.new / "new").mkdir()
        (self.new / "new/file").write_text("added")
        for p in self.old, self.app:
            (p / "removed").write_text("obsolete")
        for root in (self.old, self.app):
            (root / "package-lock.json").write_text("lock")
        (self.new / "package-lock.json").write_text("different")
        seal(self.old, "old-v1")
        seal(self.new, "new-v2")
        self.args = (self.old, self.new, self.app)

    def test_npm_lock_and_manifest_never_migrate_separately(self):
        for root in self.args:
            folder = root / "client"
            folder.mkdir()
            version = "new" if root == self.new else "old"
            for name in ("package.json", "package-lock.json"):
                (folder / name).write_text(version)
            if root != self.app:
                (root / ".koi-sources.json").unlink()
                seal(root, version)
        before = index(self.app)
        plan = preview(*self.args)
        self.assertEqual(plan["conflicts"], ["client/package-lock.json", "client/package.json"])
        with self.assertRaises(ValueError):
            apply(*self.args, self.store, plan["planId"])
        self.assertEqual(before, index(self.app))
        self.assertFalse(self.store.exists())
        (self.app / "client/package-lock.json").write_text("new")
        self.assertEqual(preview(*self.args)["conflicts"], ["client/package.json"])
        (self.app / "client/package.json").write_text("new")
        self.assertFalse(preview(*self.args)["conflicts"])

    def test_round_trip(self):
        before = index(self.app)
        plan = preview(*self.args)
        self.assertEqual(before, index(self.app))
        apply(*self.args, self.store, plan["planId"])
        self.assertEqual((self.app / "keep").read_text(), "business")
        self.assertEqual(preview(*self.args)["updates"], [])
        self.assertEqual((self.app / "package-lock.json").read_text(), "lock")
        self.assertEqual((self.app / "removed").read_text(), "obsolete")
        self.assertEqual(rollback(self.app, self.store)["restored"], 2)
        self.assertEqual(rollback(self.app, self.store)["restored"], 0)
        self.assertEqual(before, index(self.app))
        self.assertFalse((self.app / "new").exists())

    def test_conflict_and_stale_preview(self):
        plan = preview(*self.args)
        (self.app / "config").write_text("edited")
        self.assertEqual(preview(*self.args)["conflicts"], ["config"])
        with self.assertRaises(ValueError):
            apply(*self.args, self.store, plan["planId"])
        self.assertFalse(self.store.exists())

    def test_late_edit(self):
        apply(*self.args, self.store, preview(*self.args)["planId"])
        (self.app / "new/file").write_text("custom")
        with self.assertRaises(ValueError):
            rollback(self.app, self.store)
        self.assertEqual((self.app / "config").read_text(), "changed")

    def test_interrupted(self):
        before = index(self.app)
        apply(*self.args, self.store, preview(*self.args)["planId"])
        (self.app / "config").write_text("original")
        rollback(self.app, self.store)
        self.assertEqual(before, index(self.app))

    def test_incomplete_and_missing_sources(self):
        (self.new / "config").unlink()
        with self.assertRaisesRegex(ValueError, "incomplete"):
            preview(*self.args)
        (self.new / ".koi-sources.json").unlink()
        with self.assertRaisesRegex(ValueError, "missing"):
            preview(*self.args)

    def test_resume(self):
        from unittest.mock import patch

        import migrate

        before = index(self.app)
        plan = preview(*self.args)
        original = migrate.replace

        def interrupt(path, data, mode):
            if path.name == "file":
                raise OSError("interrupted")
            original(path, data, mode)

        with patch.object(migrate, "replace", interrupt), self.assertRaises(OSError):
            apply(*self.args, self.store, plan["planId"])
        self.assertEqual(resume(*self.args, self.store, plan["planId"])["resumed"], 1)
        self.assertEqual(resume(*self.args, self.store, plan["planId"])["resumed"], 0)
        rollback(self.app, self.store)
        self.assertEqual(index(self.app), before)

    def test_plan_bound_to_directory(self):
        import shutil

        plan = preview(*self.args)
        other = self.app.parent / "sibling"
        shutil.copytree(self.app, other)
        with self.assertRaises(ValueError):
            apply(self.old, self.new, other, self.store, plan["planId"])

    def test_content_addressed_history(self):
        from migrate import sha

        (self.new / ".koi-sources.json").unlink()
        folder = self.new / ".blueprint/baseline"
        folder.mkdir(parents=True)
        key = ".blueprint/baseline/" + sha(b"new content")
        (self.new / key).write_bytes(b"new content")
        (self.new / ".flutter-plugins-dependencies").write_text("local paths")
        seal(self.new, "other")
        plan = preview(*self.args)
        apply(*self.args, self.store, plan["planId"])
        self.assertEqual((self.app / key).read_bytes(), b"new content")
        self.assertFalse((self.app / ".flutter-plugins-dependencies").exists())
        rollback(self.app, self.store)
        self.assertFalse((self.app / key).exists())
        (self.app / key).parent.mkdir(parents=True, exist_ok=True)
        (self.app / key).write_bytes(b"local")
        self.assertIn(key, preview(*self.args)["conflicts"])
        (self.new / ".koi-sources.json").unlink()
        (self.new / key).write_bytes(b"corrupt")
        seal(self.new, "other")
        with self.assertRaises(ValueError):
            preview(*self.args)

    def test_incomplete_flutter_history_never_changes_project(self):
        import json

        from migrate import sha

        key = sha(b"baseline")
        row = dict(
            schema=2,
            source=dict(generatorVersion=2, sourceSha256=key),
            managedFiles={"config": {"sha256": key, "sourceSha256": key}},
        )
        for root in (self.old, self.new, self.app):
            (root / ".blueprint/baseline").mkdir(parents=True)
            (root / ".blueprint/baseline" / key).write_bytes(b"baseline")
            (root / "blueprint.json").write_text(json.dumps(row))
            if root != self.app:
                (root / ".koi-sources.json").unlink()
                seal(root, root.name)
        plan = preview(*self.args)
        for bad in ({"schema": 1}, {**row, "managedFiles": {}}, {**row, "source": {}}):
            (self.app / "blueprint.json").write_text(json.dumps(bad))
            before = index(self.app)
            with self.assertRaises(ValueError):
                apply(*self.args, self.store, plan["planId"])
            self.assertEqual(before, index(self.app))
            self.assertFalse(self.store.exists())
        (self.app / "blueprint.json").write_text(json.dumps(row))
        (self.app / ".blueprint/baseline" / key).unlink()
        with self.assertRaisesRegex(ValueError, "damaged"):
            preview(*self.args)

    def test_resume_requires_recoverable_already_applied_files(self):
        from unittest.mock import patch

        import migrate

        plan = preview(*self.args)
        original = migrate.replace

        def interrupt(path, data, mode):
            if path.name == "file":
                raise OSError("interrupted")
            original(path, data, mode)

        with patch.object(migrate, "replace", interrupt), self.assertRaises(OSError):
            apply(*self.args, self.store, plan["planId"])
        copy = self.store / "files/config"
        body = copy.read_bytes()
        copy.unlink()
        for bad in (None, b"corrupt"):
            if bad is not None:
                copy.write_bytes(bad)
            with self.assertRaisesRegex(ValueError, "backup"):
                resume(*self.args, self.store, plan["planId"])
            self.assertFalse((self.app / "new/file").exists())
        copy.write_bytes(body)
        self.assertEqual(resume(*self.args, self.store, plan["planId"])["resumed"], 1)
        self.assertEqual(rollback(self.app, self.store)["restored"], 2)
