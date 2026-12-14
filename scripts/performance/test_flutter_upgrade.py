"""真实的文件树，手工定制与受管版本必须分别保留。"""

import os
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import migrate as m


class FlutterUpgrade(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base, self.source, self.project, self.backup = [
            Path(temp.name).resolve() / n for n in ("before", "next", "app", "backup")
        ]
        self.args = self.base, self.source, self.project
        for root in self.args:
            root.mkdir()
            for name in ("a", "z"):
                (root / name).write_text("new" if root == self.source else "old")

    def plan(self):
        for root in self.args[:2]:
            m.seal(root, root.name)
        return m.preview(*self.args)

    def test_manifest_in_nested_member_and_workspace_lock(self):
        for root in self.args:
            (root / "apps/app").mkdir(parents=True)
            for f in ("apps/app/pubspec.yaml", "pubspec.lock"):
                (root / f).write_text("v2" if root == self.source else "v1")
        plan = self.plan()
        self.assertEqual(plan["conflicts"], ["apps/app/pubspec.yaml", "pubspec.lock"])
        with self.assertRaises(ValueError):
            m.apply(*self.args, self.backup, plan["planId"])
        self.assertFalse(self.backup.exists())

    def test_upgrade_does_not_copy_transient_workspace_evidence(self):
        for f in (
            "history/search/000001.json",
            "history/search/000002.json",
            ".blueprint/reference-history/a.json",
            "apps/demo/performance/history/run.json",
        ):
            p = self.source / f
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text("source history")
        plan = self.plan()
        self.assertEqual([i["path"] for i in plan["updates"]], ["a", "z"])

    def test_late_permission_edits_are_preserved(self):
        plan = self.plan()
        m.apply(*self.args, self.backup, plan["planId"])
        target = self.project / "z"
        os.chmod(target, 0o700)
        before = m.index(self.project)
        with self.assertRaises(ValueError):
            m.rollback(self.project, self.backup)
        self.assertEqual(m.index(self.project), before)
        self.assertEqual(target.stat().st_mode & 0o777, 0o700)

    def test_resume_detects_edits_to_previously_merged_dependency(self):
        for root in self.args:
            (root / "pubspec.lock").write_text("v1" if root == self.base else "v2")
            (root / "pubspec.yaml").write_text("v1" if root == self.base else "v2")
        plan = self.plan()
        self.assertFalse(plan["conflicts"])
        with patch.object(m, "replace", side_effect=OSError("中断")):
            with self.assertRaises(OSError):
                m.apply(*self.args, self.backup, plan["planId"])
        (self.project / "pubspec.yaml").write_text("edited after approval")
        with self.assertRaises(ValueError):
            m.resume(*self.args, self.backup, plan["planId"])
        self.assertEqual((self.project / "a").read_text(), "old")

    def test_ignore_flutter_build_artifacts(self):
        p = self.source / "android/local.properties"
        p.parent.mkdir()
        p.write_text("local sdk")
        (self.source / "ios/Flutter/ephemeral").mkdir(parents=True)
        (self.source / "ios/Flutter/ephemeral/path").write_text("metadata")
        plan = self.plan()
        self.assertEqual([i["path"] for i in plan["updates"]], ["a", "z"])
