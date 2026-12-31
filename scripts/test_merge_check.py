import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import merge_check


class MergeCheckTests(unittest.TestCase):
    def _git(self, repo, *args):
        return subprocess.run(
            ["git", *args], cwd=repo, check=True, capture_output=True, text=True,
            env={**os.environ, "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "t@local",
                 "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "t@local"},
        ).stdout.strip()

    def test_detects_clean_conflict_and_project_diff(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            self._git(repo, "init", "-b", "main")
            self._git(repo, "config", "commit.gpgsign", "false")
            (repo / "RemoteFiles.xcodeproj").mkdir()
            (repo / "RemoteFiles.xcodeproj/project.pbxproj").write_text("base\n")
            (repo / "one.swift").write_text("let a = 1\n")
            (repo / "two.swift").write_text("let b = 1\n")
            self._git(repo, "add", ".")
            self._git(repo, "commit", "-m", "base")
            base = self._git(repo, "rev-parse", "HEAD")

            self._git(repo, "checkout", "-b", "pr1", base)
            (repo / "one.swift").write_text("let a = 2\n")
            self._git(repo, "commit", "-am", "pr1")

            self._git(repo, "checkout", "-b", "pr2", base)
            (repo / "two.swift").write_text("let b = 2\n")
            self._git(repo, "commit", "-am", "pr2")

            self._git(repo, "checkout", "-b", "pr3", base)
            (repo / "one.swift").write_text("let a = 3\n")
            (repo / "RemoteFiles.xcodeproj/project.pbxproj").write_text("changed\n")
            self._git(repo, "commit", "-am", "pr3")
            self._git(repo, "checkout", "main")

            clean = merge_check.check_merges(repo, "main", ["pr1", "pr2"], merge_check.PROJECT_PATHS)
            self.assertTrue(clean["ok"])
            self.assertEqual(clean["distinctFullTrees"], 1)

            bad = merge_check.check_merges(repo, "main", ["pr1", "pr3"], merge_check.PROJECT_PATHS)
            self.assertFalse(bad["ok"])
            self.assertIn("one.swift", bad["conflicts"].get("pr3", []) + bad["conflicts"].get("pr1", []))
            self.assertEqual(bad["forbiddenDiffs"], {"pr3": ["RemoteFiles.xcodeproj/project.pbxproj"]})

            # Advancing main's project.pbxproj after pr1/pr2 forked must not blame pr1 or pr2.
            (repo / "RemoteFiles.xcodeproj/project.pbxproj").write_text("main-updated\n")
            self._git(repo, "commit", "-am", "main updates project")
            after_main_advance = merge_check.check_merges(repo, "main", ["pr1", "pr2"], merge_check.PROJECT_PATHS)
            self.assertTrue(after_main_advance["ok"])
            self.assertEqual(after_main_advance["forbiddenDiffs"], {})
            self.assertEqual(self._git(repo, "status", "--porcelain"), "")


if __name__ == "__main__":
    unittest.main()
