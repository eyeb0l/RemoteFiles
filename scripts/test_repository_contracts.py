import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from ci_scope import changed_paths

ROOT = Path(__file__).resolve().parents[1]


def missing_notes(paths, root):
    packages = {path.split("/")[1] for path in paths if path.startswith("Vendor/") and path.count("/") >= 2}
    missing = []
    for name in sorted(packages):
        package = Path("Vendor", name)
        note = package / "UPSTREAM.md"
        if not (root / package).is_dir():
            continue
        actual = root / note
        if note.as_posix() not in paths or not actual.is_file() or not actual.read_text().strip():
            missing.append(note)
    return missing


class RepositoryContractsTests(unittest.TestCase):
    def test_repository_excluded_artifacts_are_untracked(self):
        tracked = subprocess.check_output(["git", "ls-files", "--cached", "--ignored",
                                          "--exclude-per-directory=.gitignore", "-z"], cwd=ROOT)
        self.assertEqual(tracked, b"", "Tracked files match repository ignore rules: " + repr(tracked))

    def test_package_and_xcode_resolve_the_same_dependencies(self):
        xcode = ROOT / "RemoteFiles.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"

        def pins(path):
            return sorted(json.loads(path.read_text())["pins"], key=lambda pin: pin["identity"])

        self.assertEqual(pins(ROOT / "Package.resolved"), pins(xcode))

    def test_changed_vendors_have_provenance(self):
        if "PROVENANCE_BASE" in os.environ:
            head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
            paths = changed_paths(os.environ["PROVENANCE_BASE"], head)
        else:
            paths = subprocess.check_output(["git", "diff", "--no-renames", "--name-only", "-z", "HEAD"],
                                            cwd=ROOT, text=True).split("\0")
        self.assertEqual(missing_notes(set(paths), ROOT), [], "Update each changed vendor's own UPSTREAM.md")

    def test_vendor_updates_need_the_surviving_packages_own_note(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            note = Path("Vendor/Textual/UPSTREAM.md")
            (root / note.parent).mkdir(parents=True)
            (root / note).write_text("Upstream revision and reason for the local change.\n")
            source = "Vendor/Textual/Sources/Formatter.swift"
            self.assertEqual(missing_notes({source, "Vendor/Citadel/UPSTREAM.md"}, root), [note])
            self.assertEqual(missing_notes({source, str(note), "Vendor/Removed/Package.swift"}, root), [])
            (root / note).unlink()
            self.assertEqual(missing_notes({source, str(note)}, root), [note])
