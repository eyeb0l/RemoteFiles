import argparse
import fcntl
import os
from pathlib import Path
import tempfile
import unittest

import local_build as build


class LocalBuildTests(unittest.TestCase):
    def test_switching_trees_compares_bytes_and_removes_old_inputs(self):
        with tempfile.TemporaryDirectory() as directory:
            source, mirror = (Path(directory) / name for name in ("source", "mirror"))
            source.mkdir()
            test = source / "Case.swift"
            test.write_text("old")
            (source / ".build").mkdir()
            build.sync(source, mirror)
            cached = mirror / test.name
            os.utime(cached, (100, 100))
            build.sync(source, mirror)
            self.assertEqual(cached.stat().st_mtime, 100)
            self.assertFalse((mirror / ".build").exists())
            test.write_text("new")
            os.utime(test, (100, 100))
            build.sync(source, mirror)
            self.assertEqual(cached.read_text(), "new")
            test.unlink()
            (source / "New.swift").write_text("added")
            build.sync(source, mirror)
            self.assertFalse(cached.exists())
            self.assertEqual((mirror / "New.swift").read_text(), "added")

    def test_rejects_links_in_either_tree(self):
        with tempfile.TemporaryDirectory() as directory:
            link, file = (Path(directory) / name for name in ("link", "file"))
            file.write_text("content")
            link.symlink_to(file)
            with self.assertRaises(ValueError):
                build.sync(link, file)
            with self.assertRaises(ValueError):
                build.sync(file, link)

    def test_busy_cache_stops_before_touching_source(self):
        with tempfile.TemporaryDirectory() as directory:
            cache = Path(directory)
            with (cache / "lock").open("a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                with self.assertRaisesRegex(SystemExit, "cache busy"):
                    build.run(None, cache)
                self.assertFalse((cache / "source").exists())

    def test_commands_always_rebuild_and_preserve_selection(self):
        cache = Path("/path with spaces")
        swift = build.command(argparse.Namespace(action="swift", filter="One|Two"), cache)
        self.assertEqual(swift, ["swift", "test", "-j", "2", "--force-resolved-versions", "--filter", "One|Two"])
        for bundle, scheme in build.SCHEMES.items():
            args = argparse.Namespace(action="xcode", only=bundle + "/Example/testOne", simulator=None)
            compile_only = build.command(args, cache)
            self.assertEqual(compile_only[-1], "build-for-testing")
            self.assertIn("generic/platform=iOS Simulator", compile_only)
            args.simulator = "dedicated"
            run = build.command(args, cache)
            self.assertEqual(run[-1], "test")
            self.assertIn("platform=iOS Simulator,id=dedicated", run)
            for command in (compile_only, run):
                self.assertIn("-only-testing:" + args.only, command)
                self.assertIn("-onlyUsePackageVersionsFromResolvedFile", command)
                self.assertIn(str(cache / "DerivedData"), command)
                self.assertEqual(command[command.index("-scheme") + 1], scheme)


if __name__ == "__main__":
    unittest.main()
